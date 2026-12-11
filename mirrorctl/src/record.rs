//! `mirrorctl record`: start the stream, receive it (rtx: reorder + NACK), keep the board
//! alive, feed the TS to ffmpeg (MKV, FLAC audio at the true sample rate), stop, summarise.

use crate::ctl::Ctl;
use crate::ffmpeg::{self, Ffmpeg};
use crate::proto::{self, Format, Reply};
use crate::rtx::{self, Rtx};
use crate::sys;
use crate::ts::{PesTail, Tracker, PKT};
use std::fs::File;
use std::io::{BufWriter, ErrorKind, Write};
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// What the output side must do, in order.
#[derive(Debug, PartialEq, Eq)]
pub enum SegEvent {
    /// close the current output (if any) and open a new one at this audio rate
    Open(u32),
    /// TS bytes for the current output
    Data(Vec<u8>),
}

/// Splits the TS into output segments by audio sample rate. The rate comes from the PMT's
/// PMAI descriptor (per stream, exact at a change: the board sends the new PMT before the
/// first PES at the new rate); until it is known the TS is held back. A rate change starts a
/// new segment at the PMT packet (with the last PAT in front, so ffmpeg finds the program).
#[derive(Default)]
pub struct Segmenter {
    pub tracker: Tracker,
    pub rate: Option<u32>,
    held: Vec<u8>,
    pub rate_changes: u32,
    pub from_pmt: bool,
}

impl Segmenter {
    pub fn push(&mut self, data: &[u8], ev: &mut Vec<SegEvent>) {
        for p in data.chunks(PKT) {
            if let Some(hz) = self.tracker.packet(p).and_then(|pmt| pmt.audio_hz()) {
                match self.rate {
                    None => {
                        self.rate = Some(hz);
                        self.from_pmt = true;
                        ev.push(SegEvent::Open(hz));
                    }
                    Some(r) if r != hz => {
                        if !self.held.is_empty() {
                            ev.push(SegEvent::Data(std::mem::take(&mut self.held)));
                        }
                        ev.push(SegEvent::Open(hz));
                        self.rate = Some(hz);
                        self.from_pmt = true;
                        self.rate_changes += 1;
                        if let Some(pat) = self.tracker.last_pat {
                            self.held.extend_from_slice(&pat);
                        }
                    }
                    _ => {}
                }
            }
            self.held.extend_from_slice(p);
        }
        if self.rate.is_some() && !self.held.is_empty() {
            ev.push(SegEvent::Data(std::mem::take(&mut self.held)));
        }
    }

    /// No PMAI seen (yet): open at `hz` with what is held.
    pub fn force_open(&mut self, hz: u32, ev: &mut Vec<SegEvent>) {
        if self.rate.is_some() {
            return;
        }
        self.rate = Some(hz);
        ev.push(SegEvent::Open(hz));
        if !self.held.is_empty() {
            ev.push(SegEvent::Data(std::mem::take(&mut self.held)));
        }
    }

    pub fn held_bytes(&self) -> usize {
        self.held.len()
    }
}

/// OUT.mkv, OUT-2.mkv, OUT-3.mkv, ...
pub fn segment_path(out: &Path, n: u32) -> PathBuf {
    if n <= 1 {
        return out.to_path_buf();
    }
    let stem = out.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let name = match out.extension() {
        Some(e) => format!("{}-{}.{}", stem, n, e.to_string_lossy()),
        None => format!("{}-{}", stem, n),
    };
    out.with_file_name(name)
}

pub struct Options {
    pub out: PathBuf,
    pub format: Format,
    pub stream_port: u16,
    pub bind: IpAddr,
    pub seconds: Option<f64>,
    pub ts_out: Option<PathBuf>,
    pub set: Vec<String>,
    pub audio_rate: Option<u32>,
    pub ff: ffmpeg::Options,
    pub wait_s: f64,
    pub idle_s: f64,
    pub pmt_wait_s: f64,
    pub rtx: rtx::Config,
    pub rcvbuf: usize,
    pub drop: f64,
    pub quiet: bool,
}

struct Output {
    opts: ffmpeg::Options,
    base: PathBuf,
    cur: Option<Ffmpeg>,
    done: Vec<(PathBuf, u32, Result<std::process::ExitStatus, String>)>,
    n: u32,
    failed: bool,
}

impl Output {
    fn apply(&mut self, ev: Vec<SegEvent>) {
        for e in ev {
            match e {
                SegEvent::Open(hz) => {
                    self.close();
                    self.n += 1;
                    let path = segment_path(&self.base, self.n);
                    if self.n > 1 {
                        eprintln!("mirrorctl: audio rate changed to {} Hz: new file {}", hz, path.display());
                    }
                    match Ffmpeg::spawn(&path, hz, &self.opts) {
                        Ok(f) => self.cur = Some(f),
                        Err(e) => {
                            eprintln!("mirrorctl: {}", e);
                            self.failed = true;
                        }
                    }
                }
                SegEvent::Data(d) => {
                    if let Some(f) = &mut self.cur {
                        if !f.write(d) && !self.failed {
                            eprintln!("mirrorctl: ffmpeg stopped taking input (see its messages above)");
                            self.failed = true;
                        }
                    }
                }
            }
        }
    }
    fn close(&mut self) {
        if let Some(f) = self.cur.take() {
            let (p, hz) = (f.path.clone(), f.audio_hz);
            let st = f.finish();
            self.done.push((p, hz, st));
        }
    }
}

struct Xorshift(u64);
impl Xorshift {
    fn chance(&mut self, p: f64) -> bool {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % 1_000_000) as f64 / 1e6 < p
    }
}

/// Audio rate to use when the PMT has no PMAI: the board's `status` (aud_hz, else the
/// synthetic source's rate), else 48 kHz.
fn rate_from_status(r: &Reply) -> Option<u32> {
    let ok = |v: u64| matches!(v, 32_000 | 44_100 | 48_000);
    if let Some(v) = r.get_u64("aud_hz").filter(|&v| ok(v)) {
        return Some(v as u32);
    }
    if r.get("source") == Some("synth") || r.get("cap_src") == Some("synth") {
        return r.get_u64("synth_fs").filter(|&v| ok(v)).map(|v| v as u32);
    }
    None
}

/// Received TS (in stream order) to the TS file and the segmenter, held back from the start
/// of an incomplete PES (`PesTail`) so the recording can end on a PES boundary.
fn deliver(data: Vec<u8>, tail: &mut PesTail, seg: &mut Segmenter, out: &mut Output,
           ev: &mut Vec<SegEvent>, ts_file: &mut Option<BufWriter<File>>, ts_bytes: &mut u64) {
    let data = tail.push(&data);
    write_out(data, seg, out, ev, ts_file, ts_bytes);
}

fn write_out(data: Vec<u8>, seg: &mut Segmenter, out: &mut Output, ev: &mut Vec<SegEvent>,
             ts_file: &mut Option<BufWriter<File>>, ts_bytes: &mut u64) {
    if data.is_empty() {
        return;
    }
    *ts_bytes += data.len() as u64;
    if let Some(f) = ts_file {
        if let Err(e) = f.write_all(&data) {
            eprintln!("mirrorctl: writing the TS file: {}", e);
            *ts_file = None;
        }
    }
    seg.push(&data, ev);
    out.apply(std::mem::take(ev));
}

pub fn run(ctl: &Ctl, o: &Options) -> i32 {
    if o.out.exists() && !o.ff.overwrite {
        eprintln!("mirrorctl: {} exists (use --force to overwrite)", o.out.display());
        return 2;
    }
    // can we write there? (ffmpeg opens the file only after probing the stream)
    match File::create(&o.out) {
        Ok(_) => {
            let _ = std::fs::remove_file(&o.out);
        }
        Err(e) => {
            eprintln!("mirrorctl: cannot write {}: {}", o.out.display(), e);
            return 1;
        }
    }
    // 1. stream socket first, so nothing is lost after `start`
    let sock = match UdpSocket::bind(SocketAddr::new(o.bind, o.stream_port)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("mirrorctl: cannot listen on {}:{}: {}", o.bind, o.stream_port, e);
            return 1;
        }
    };
    let got = sys::set_rcvbuf(&sock, o.rcvbuf);
    if !o.quiet {
        eprintln!("mirrorctl: receiving on {}:{}, socket buffer {} bytes{}", o.bind, o.stream_port,
                  got.map(|g| g.to_string()).unwrap_or_else(|| "?".into()),
                  match got {
                      Some(g) if g < 4 << 20 => " (small: raise net.core.rmem_max, see README)",
                      _ => "",
                  });
    }
    let _ = sock.set_read_timeout(Some(Duration::from_millis(5)));
    let nack_sock = match UdpSocket::bind(SocketAddr::new(o.bind, 0)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("mirrorctl: NACK socket: {}", e);
            return 1;
        }
    };
    let _ = nack_sock.set_nonblocking(true);

    let mut ts_file = match &o.ts_out {
        Some(p) => {
            if p.exists() && !o.ff.overwrite {
                eprintln!("mirrorctl: {} exists (use --force to overwrite)", p.display());
                return 2;
            }
            match File::create(p) {
                Ok(f) => Some(BufWriter::with_capacity(1 << 20, f)),
                Err(e) => {
                    eprintln!("mirrorctl: {}: {}", p.display(), e);
                    return 1;
                }
            }
        }
        None => None,
    };

    // 2. settings, status (fallback rate), start
    if !o.set.is_empty() {
        let cmd = match proto::set_cmd(&o.set) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("mirrorctl: {}", e);
                return 2;
            }
        };
        match ctl.request(&cmd) {
            Ok(r) if r.ok => eprintln!("{}", r.text),
            Ok(r) => {
                eprintln!("mirrorctl: board refused '{}': {}", cmd, r.text);
                return 1;
            }
            Err(e) => {
                eprintln!("mirrorctl: {}", e);
                return 1;
            }
        }
    }
    let mut fallback_hz = match ctl.request("status") {
        Ok(r) => rate_from_status(&r),
        Err(e) => {
            eprintln!("mirrorctl: {}", e);
            return 1;
        }
    };
    let start = proto::start_cmd(Some(o.stream_port), Some(o.format));
    match ctl.request(&start) {
        Ok(r) if r.ok => {
            eprintln!("{}", r.text);
            if let Some((dst, f)) = r.start_info() {
                if f != o.format.name() {
                    eprintln!("mirrorctl: the board started format {} to {}, not {}", f, dst, o.format.name());
                }
            }
        }
        Ok(r) => {
            eprintln!("mirrorctl: board refused '{}': {}", start, r.text);
            return 1;
        }
        Err(e) => {
            eprintln!("mirrorctl: {}", e);
            return 1;
        }
    }

    // 3. receive
    let t0 = Instant::now();
    let now_us = || t0.elapsed().as_micros() as u64;
    let board_ip = ctl.board.ip();
    let mut rtx = Rtx::new(o.rtx);
    let mut seg = Segmenter::default();
    let mut tail = PesTail::default();
    let mut out = Output { opts: o.ff.clone(), base: o.out.clone(), cur: None, done: Vec::new(), n: 0,
                           failed: false };
    if let Some(hz) = o.audio_rate {
        let mut ev = Vec::new();
        seg.force_open(hz, &mut ev);
        out.apply(ev);
    }
    let mut buf = vec![0u8; 65536];
    let mut ev = Vec::new();
    let mut t_first: Option<u64> = None;
    let mut t_last = 0u64;
    let mut t_tick = 0u64;
    let mut t_keep = 0u64;
    let mut t_rep = 0u64;
    let mut stopping: Option<u64> = None;
    let mut stop_reason = String::new();
    let mut ints_seen = 0;
    let mut wire_bytes = 0u64;
    let mut rep_bytes = 0u64;
    let mut ts_dgrams = 0u64;
    let mut ts_bad = 0u64;
    let mut ts_bytes = 0u64;
    let mut foreign = 0u64;
    let mut dropped_here = 0u64;
    let mut rng = Xorshift(0x2545_F491_4F6C_DD1D);
    let mut board_errors: Vec<String> = Vec::new();
    let mut max_backlog = 0usize;
    let drain_us = o.rtx.give_up_us + 500_000;

    loop {
        // one datagram (or a 5 ms timeout)
        match sock.recv_from(&mut buf) {
            Ok((n, src)) => {
                let now = now_us();
                if src.ip() != board_ip {
                    foreign += 1;
                } else if o.drop > 0.0 && rng.chance(o.drop) {
                    dropped_here += 1;
                } else {
                    if t_first.is_none() {
                        t_first = Some(now);
                    }
                    t_last = now;
                    wire_bytes += n as u64;
                    match o.format {
                        Format::Rtx => {
                            rtx.datagram(&buf[..n], now);
                            for d in rtx.take_output() {
                                deliver(d, &mut tail, &mut seg, &mut out, &mut ev, &mut ts_file, &mut ts_bytes);
                            }
                        }
                        _ => {
                            if n == 0 || n % PKT != 0 {
                                ts_bad += 1;
                            } else if stopping.is_none() {
                                ts_dgrams += 1;
                                deliver(buf[..n].to_vec(), &mut tail, &mut seg, &mut out, &mut ev, &mut ts_file,
                                        &mut ts_bytes);
                            }
                        }
                    }
                }
            }
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut | ErrorKind::Interrupted) => {}
            Err(e) if matches!(e.kind(), ErrorKind::ConnectionReset | ErrorKind::ConnectionRefused) => {}
            Err(e) => {
                eprintln!("mirrorctl: receive: {}", e);
                stop_reason = format!("receive error: {}", e);
                break;
            }
        }
        let now = now_us();

        // rtx: NACKs out, replies in, re-NACK / give up
        if o.format == Format::Rtx {
            if now - t_tick >= 5_000 {
                t_tick = now;
                rtx.tick(now);
                let mut rb = [0u8; 2048];
                while let Ok((n, src)) = nack_sock.recv_from(&mut rb) {
                    if src.ip() == board_ip {
                        rtx.nack_reply(&Reply::parse(&rb[..n]), now);
                    }
                }
                for d in rtx.take_output() {
                    deliver(d, &mut tail, &mut seg, &mut out, &mut ev, &mut ts_file, &mut ts_bytes);
                }
            }
            for cmd in rtx.take_nacks() {
                let _ = nack_sock.send_to(cmd.as_bytes(), ctl.board);
            }
        }

        // no PMAI after a while: fall back to the status rate
        if seg.rate.is_none() {
            if let Some(tf) = t_first {
                if now - tf >= (o.pmt_wait_s * 1e6) as u64 && seg.held_bytes() > 0 {
                    // the running stream's aud_hz is the best guess now
                    if let Some(hz) = ctl.request("status").ok().and_then(|r| rate_from_status(&r)) {
                        fallback_hz = Some(hz);
                    }
                    let hz = fallback_hz.unwrap_or(48_000);
                    eprintln!("mirrorctl: no PMAI descriptor in the PMT after {} s: audio rate {} Hz from {}",
                              o.pmt_wait_s, hz, if fallback_hz.is_some() { "the board's status" } else { "the default" });
                    seg.force_open(hz, &mut ev);
                    out.apply(std::mem::take(&mut ev));
                }
            }
        }

        // keepalive every second; read its replies
        if now - t_keep >= 1_000_000 {
            t_keep = now;
            if stopping.is_none() || o.format == Format::Rtx {
                let _ = ctl.send_only("keepalive");
            }
            for r in ctl.drain() {
                if !r.ok {
                    if board_errors.len() < 10 {
                        board_errors.push(r.text.clone());
                    }
                    if r.verb() == "idle" || r.verb() == "not-owner" {
                        if stopping.is_none() {
                            stop_reason = format!("the board stopped streaming to us ({})", r.text);
                            eprintln!("mirrorctl: {}", stop_reason);
                            rtx.stop_at();
                            stopping = Some(now);
                        }
                    }
                }
            }
            if let Some(f) = &out.cur {
                max_backlog = max_backlog.max(f.backlog());
            }
        }

        // progress
        if !o.quiet && now - t_rep >= 1_000_000 {
            let dt = (now - t_rep) as f64 / 1e6;
            t_rep = now;
            match t_first {
                None => eprintln!("  waiting for the stream ..."),
                Some(tf) => {
                    let mbps = (wire_bytes - rep_bytes) as f64 * 8.0 / dt / 1e6;
                    rep_bytes = wire_bytes;
                    if o.format == Format::Rtx {
                        let s = &rtx.stats;
                        eprintln!("  {:6.1} s  {:7.2} Mb/s  dgrams {}  lost {}  recovered {}  missing {}  unrecovered {}  CC err {}",
                                  (now - tf) as f64 / 1e6, mbps, s.received, s.lost, s.recovered,
                                  rtx.missing_count(), s.unrecovered, seg.tracker.cc_errors);
                    } else {
                        eprintln!("  {:6.1} s  {:7.2} Mb/s  dgrams {}  CC err {}",
                                  (now - tf) as f64 / 1e6, mbps, ts_dgrams, seg.tracker.cc_errors);
                    }
                }
            }
        }

        // end conditions
        let ints = sys::interrupts();
        if ints > ints_seen {
            ints_seen = ints;
            if stopping.is_none() {
                stop_reason = "Ctrl-C".into();
                eprintln!("mirrorctl: stopping (Ctrl-C again to skip waiting for re-sends)");
                rtx.stop_at();
                stopping = Some(now);
            } else {
                stop_reason = "Ctrl-C twice".into();
                break;
            }
        }
        if out.failed {
            if stopping.is_none() {
                stop_reason = "ffmpeg failed".into();
            }
            break;
        }
        match stopping {
            None => match t_first {
                None => {
                    if now >= (o.wait_s * 1e6) as u64 {
                        stop_reason = format!("no stream within {} s", o.wait_s);
                        eprintln!("mirrorctl: no datagram from the board within {} s. The board started \
                                   (it replied), so the stream is probably blocked by this PC's firewall: \
                                   allow inbound UDP {} from {} (see README).{}",
                                  o.wait_s, o.stream_port, board_ip,
                                  if foreign > 0 { format!(" ({} datagrams from other addresses ignored)", foreign) } else { String::new() });
                        break;
                    }
                }
                Some(tf) => {
                    if o.seconds.map(|s| now - tf >= (s * 1e6) as u64).unwrap_or(false) {
                        stop_reason = format!("{} s recorded", o.seconds.unwrap());
                        rtx.stop_at();
                        stopping = Some(now);
                    } else if now - t_last >= (o.idle_s * 1e6) as u64 {
                        stop_reason = format!("no data for {} s", o.idle_s);
                        eprintln!("mirrorctl: {}", stop_reason);
                        rtx.stop_at();
                        stopping = Some(now);
                    }
                }
            },
            Some(ts) => {
                if o.format != Format::Rtx || rtx.done() || now - ts >= drain_us {
                    break;
                }
            }
        }
    }

    // 4. stop, finish, summarise
    let now = now_us();
    if o.format == Format::Rtx {
        rtx.finish(now);
        for d in rtx.take_output() {
            deliver(d, &mut tail, &mut seg, &mut out, &mut ev, &mut ts_file, &mut ts_bytes);
        }
    }
    let stop_reply = ctl.request("stop");
    // the recording ends on a PES boundary: drop a PES the end cut into
    write_out(tail.finish(), &mut seg, &mut out, &mut ev, &mut ts_file, &mut ts_bytes);
    if seg.rate.is_none() && seg.held_bytes() > 0 {
        let hz = fallback_hz.unwrap_or(48_000);
        seg.force_open(hz, &mut ev);
        out.apply(std::mem::take(&mut ev));
    }
    if let Some(f) = &out.cur {
        max_backlog = max_backlog.max(f.backlog());
    }
    out.close();
    if let Some(mut f) = ts_file.take() {
        if let Err(e) = f.flush() {
            eprintln!("mirrorctl: writing the TS file: {}", e);
        }
    }
    let elapsed = t_first.map(|tf| (t_last.max(tf) - tf) as f64 / 1e6).unwrap_or(0.0);
    let rc_board = match &stop_reply {
        Ok(r) => r.text.clone(),
        Err(e) => format!("(stop: {})", e),
    };
    println!("stopped: {}; board: {}", if stop_reason.is_empty() { "?" } else { &stop_reason }, rc_board);
    println!("stream: {} format, {:.2} s, {} UDP payload bytes ({:.2} Mb/s), {} TS bytes delivered, \
              {} TS packets, CC errors {}, bad sync {}{}{}",
             o.format.name(), elapsed, wire_bytes,
             if elapsed > 0.0 { wire_bytes as f64 * 8.0 / elapsed / 1e6 } else { 0.0 },
             ts_bytes, seg.tracker.packets, seg.tracker.cc_errors, seg.tracker.bad_sync,
             if foreign > 0 { format!(", {} datagrams from other addresses ignored", foreign) } else { String::new() },
             if dropped_here > 0 { format!(", {} dropped here on purpose (--drop)", dropped_here) } else { String::new() });
    if tail.trimmed_packets > 0 {
        println!("end: trimmed the incomplete last PES ({} TS packets) so the recording ends on a PES boundary",
                 tail.trimmed_packets);
    }
    if o.format == Format::Rtx {
        println!("{}", rtx.summary());
        if !rtx.errors.is_empty() {
            println!("rtx notes: {}", rtx.errors.join(" | "));
        }
    } else {
        println!("ts: {} datagrams, {} malformed (plain ts has no retransmission: lost datagrams show \
                  as CC errors; use --format rtx)", ts_dgrams, ts_bad);
    }
    if !board_errors.is_empty() {
        println!("board said: {}", board_errors.join(" | "));
    }
    println!("audio: {} Hz ({}){}", seg.rate.map(|r| r.to_string()).unwrap_or_else(|| "-".into()),
             if o.audio_rate.is_some() { "--audio-rate" } else if seg.from_pmt { "PMT PMAI descriptor" } else { "board status / default" },
             if seg.rate_changes > 0 { format!(", {} rate change(s)", seg.rate_changes) } else { String::new() });
    if max_backlog > 1 << 20 {
        println!("ffmpeg fell behind: up to {} bytes queued", max_backlog);
    }
    let mut ok = t_first.is_some() && !out.done.is_empty() && !out.failed;
    for (p, hz, st) in &out.done {
        match st {
            Ok(s) if s.success() => println!("wrote {} (FLAC, {} Hz)", p.display(), hz),
            Ok(s) => {
                ok = false;
                println!("ffmpeg FAILED for {} ({})", p.display(), s);
            }
            Err(e) => {
                ok = false;
                println!("ffmpeg FAILED for {}: {}", p.display(), e);
            }
        }
    }
    if let Some(p) = &o.ts_out {
        println!("wrote {} (raw TS)", p.display());
    }
    if !ok {
        return 1;
    }
    if o.format == Format::Rtx && rtx.stats.unrecovered > 0 {
        return 3;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ts::tests::{board_pat, make_pmt};

    fn audio_pkt(cc: u8) -> Vec<u8> {
        let mut p = vec![0x47, 0x01, 0x01, 0x10 | cc];
        p.resize(PKT, 0xAA);
        p
    }

    #[test]
    fn segment_names() {
        assert_eq!(segment_path(Path::new("/x/rec.mkv"), 1), PathBuf::from("/x/rec.mkv"));
        assert_eq!(segment_path(Path::new("/x/rec.mkv"), 2), PathBuf::from("/x/rec-2.mkv"));
        assert_eq!(segment_path(Path::new("rec"), 3), PathBuf::from("rec-3"));
    }

    #[test]
    fn held_until_pmai_then_split_at_rate_change() {
        let mut s = Segmenter::default();
        let mut ev = Vec::new();
        let a0 = audio_pkt(0);
        // audio before the PAT/PMT is held
        s.push(&[a0.clone(), board_pat()].concat(), &mut ev);
        assert!(ev.is_empty());
        assert_eq!(s.held_bytes(), 2 * PKT);
        let pmt48 = make_pmt(0, 48000, 0);
        s.push(&[pmt48.clone(), audio_pkt(1)].concat(), &mut ev);
        assert_eq!(ev, vec![SegEvent::Open(48000),
                            SegEvent::Data([a0, board_pat(), pmt48.clone(), audio_pkt(1)].concat())]);
        ev.clear();
        // same rate again: no event other than data
        s.push(&[make_pmt(0, 48000, 1), audio_pkt(2)].concat(), &mut ev);
        assert_eq!(ev.len(), 1);
        ev.clear();
        // change to 44.1 kHz in the middle of a datagram
        let pmt44 = make_pmt(1, 44100, 2);
        s.push(&[audio_pkt(3), pmt44.clone(), audio_pkt(4)].concat(), &mut ev);
        assert_eq!(ev, vec![SegEvent::Data(audio_pkt(3)), SegEvent::Open(44100),
                            SegEvent::Data([board_pat(), pmt44, audio_pkt(4)].concat())]);
        assert_eq!(s.rate_changes, 1);
        assert!(s.from_pmt);
    }

    #[test]
    fn fallback_rate() {
        let mut s = Segmenter::default();
        let mut ev = Vec::new();
        s.push(&audio_pkt(0), &mut ev);
        s.force_open(44100, &mut ev);
        assert_eq!(ev, vec![SegEvent::Open(44100), SegEvent::Data(audio_pkt(0))]);
        assert!(!s.from_pmt);
        ev.clear();
        s.force_open(32000, &mut ev);
        assert!(ev.is_empty());
        // a PMAI later that agrees: nothing; one that differs: new segment
        s.push(&[board_pat(), make_pmt(0, 44100, 0)].concat(), &mut ev);
        assert_eq!(ev.len(), 1);
        ev.clear();
        s.push(&make_pmt(1, 48000, 1), &mut ev);
        assert_eq!(ev[0], SegEvent::Open(48000));

        let r = Reply::parse(b"ok status streaming=1 aud_hz=44100 source=pl synth_fs=48000");
        assert_eq!(rate_from_status(&r), Some(44100));
        let r = Reply::parse(b"ok status streaming=0 port=5004 source=synth synth_fs=32000");
        assert_eq!(rate_from_status(&r), Some(32000));
        let r = Reply::parse(b"ok status streaming=0 source=pl synth_fs=32000 aud_hz=0");
        assert_eq!(rate_from_status(&r), None);
    }
}
