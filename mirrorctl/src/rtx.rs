//! The `rtx` stream receiver (docs/protocol.md, "rtx"): sequence numbers, a reorder buffer,
//! NACKs with retry and give-up, statistics. Pure state machine: the caller feeds datagrams
//! and the time (microseconds, any monotonic origin), sends the NACK requests it produces and
//! writes the TS it releases (in sequence order: exactly the board's TS, minus what was given
//! up).

use crate::proto::{self, Reply};
use std::collections::{HashMap, HashSet, VecDeque};

pub const MAGIC: u32 = 0x504D_5453; // "PMTS"
pub const HDR_LEN: usize = 16;
pub const FLAG_RETX: u8 = 1;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Header {
    pub version: u8,
    pub flags: u8,
    pub hlen: usize,
    pub seq: u32,
    pub stream_id: u32,
}

pub fn parse_header(d: &[u8]) -> Option<Header> {
    if d.len() < HDR_LEN {
        return None;
    }
    let magic = u32::from_be_bytes([d[0], d[1], d[2], d[3]]);
    let hlen = u16::from_be_bytes([d[6], d[7]]) as usize;
    if magic != MAGIC || d[4] != 1 || hlen < HDR_LEN || hlen > d.len() {
        return None;
    }
    Some(Header {
        version: d[4],
        flags: d[5],
        hlen,
        seq: u32::from_be_bytes([d[8], d[9], d[10], d[11]]),
        stream_id: u32::from_be_bytes([d[12], d[13], d[14], d[15]]),
    })
}

#[derive(Clone, Copy, Debug)]
pub struct Config {
    /// re-NACK what is still missing this often
    pub retry_us: u64,
    /// give up on a datagram this long after the gap was seen
    pub give_up_us: u64,
    /// a jump larger than this is not NACKed (more than the board can re-send)
    pub max_gap: u32,
    /// a first datagram numbered below this: NACK the ones before it (streams start at 0)
    pub start_slack: u32,
}

impl Default for Config {
    fn default() -> Self {
        Config { retry_us: 40_000, give_up_us: 1_500_000, max_gap: 65_536, start_slack: 64 }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    /// distinct datagrams received the first time they were sent
    pub received: u64,
    /// datagrams with the retransmission flag (incl. duplicates and late ones)
    pub retx_received: u64,
    /// sequence numbers found missing (gaps)
    pub lost: u64,
    /// missing datagrams that arrived later (re-sent or late)
    pub recovered: u64,
    /// missing datagrams given up (timeout, expired at the board, or a jump too large)
    pub unrecovered: u64,
    /// of those, given up because the board said they had expired
    pub expired: u64,
    /// datagrams received twice
    pub duplicate: u64,
    /// datagrams that arrived after they had been given up
    pub late: u64,
    /// malformed, wrong magic/version, or of another stream id
    pub bad: u64,
    pub other_stream: u64,
    pub nack_requests: u64,
    pub nack_datagrams: u64,
    pub nack_replies: u64,
    /// the board restarted the stream (a new stream id took over)
    pub stream_switches: u64,
    pub max_recovery_us: u64,
    /// datagrams written out (incl. the TS of recovered ones)
    pub delivered: u64,
}

struct Missing {
    t_seen: u64,
    t_nack: u64,
    gave_up: bool,
}

pub struct Rtx {
    cfg: Config,
    pub stream_id: Option<u32>,
    first_seq: u32,
    next_seq: u32, // next to write
    max_seq: u32,  // highest seen (next_seq - 1 before the first)
    pending: HashMap<u32, Vec<u8>>,
    missing: HashMap<u32, Missing>,
    given_up: HashSet<u32>,
    given_up_order: VecDeque<u32>,
    cutoff: Option<u32>,
    t_last_own: u64,
    outstanding: VecDeque<(u64, Vec<(u32, u32)>)>,
    out: Vec<Vec<u8>>,
    nacks: Vec<String>,
    pub errors: Vec<String>,
    pub stats: Stats,
}

/// a - b in sequence space, as a signed distance
fn diff(a: u32, b: u32) -> i64 {
    a.wrapping_sub(b) as i32 as i64
}

impl Rtx {
    pub fn new(cfg: Config) -> Rtx {
        Rtx {
            cfg,
            stream_id: None,
            first_seq: 0,
            next_seq: 0,
            max_seq: 0,
            pending: HashMap::new(),
            missing: HashMap::new(),
            given_up: HashSet::new(),
            given_up_order: VecDeque::new(),
            cutoff: None,
            t_last_own: 0,
            outstanding: VecDeque::new(),
            out: Vec::new(),
            nacks: Vec::new(),
            errors: Vec::new(),
            stats: Stats::default(),
        }
    }

    /// TS payloads released in sequence order since the last call.
    pub fn take_output(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.out)
    }
    /// NACK requests to send to the board's control port.
    pub fn take_nacks(&mut self) -> Vec<String> {
        std::mem::take(&mut self.nacks)
    }
    pub fn missing_count(&self) -> usize {
        self.missing.values().filter(|m| !m.gave_up).count()
    }
    /// Datagrams the stream had up to the last one written.
    pub fn expected(&self) -> u64 {
        self.stats.delivered + self.stats.unrecovered
    }

    fn begin(&mut self, h: &Header) {
        self.stream_id = Some(h.stream_id);
        self.first_seq = if h.seq < self.cfg.start_slack { 0 } else { h.seq };
        self.next_seq = self.first_seq;
        self.max_seq = self.first_seq.wrapping_sub(1);
    }

    pub fn datagram(&mut self, d: &[u8], now: u64) {
        let Some(h) = parse_header(d) else {
            self.stats.bad += 1;
            return;
        };
        let payload = &d[h.hlen..];
        if payload.is_empty() || payload.len() % crate::ts::PKT != 0 {
            self.stats.bad += 1;
            return;
        }
        match self.stream_id {
            None => self.begin(&h),
            Some(id) if id != h.stream_id => {
                // an old stream's straggler, or the board restarted the stream (a repeated
                // `start`): switch once ours has been silent for 300 ms
                if now.saturating_sub(self.t_last_own) < 300_000 || self.cutoff.is_some() {
                    self.stats.other_stream += 1;
                    return;
                }
                self.finish(now);
                self.missing.clear();
                self.outstanding.clear();
                self.stats.stream_switches += 1;
                self.errors.push(format!("the board restarted the stream (id {:08x} -> {:08x})", id, h.stream_id));
                self.begin(&h);
            }
            _ => {}
        }
        self.t_last_own = now;
        let seq = h.seq;
        let retx = h.flags & FLAG_RETX != 0;
        if retx {
            self.stats.retx_received += 1;
        }
        if let Some(c) = self.cutoff {
            if diff(seq, c) > 0 {
                return; // stopping: nothing new
            }
        }
        if diff(seq, self.next_seq) < 0 || self.pending.contains_key(&seq) {
            if self.given_up.contains(&seq) {
                self.stats.late += 1;
            } else {
                self.stats.duplicate += 1;
            }
            return;
        }
        if let Some(m) = self.missing.remove(&seq) {
            if m.gave_up {
                // given up but not yet flushed past: still in time, take it
                self.stats.unrecovered -= 1;
                if self.given_up.remove(&seq) {
                    self.given_up_order.retain(|&s| s != seq);
                }
            }
            self.stats.recovered += 1;
            self.stats.max_recovery_us = self.stats.max_recovery_us.max(now.saturating_sub(m.t_seen));
        } else if diff(seq, self.max_seq) <= 0 {
            // below the highest seen but never missing and not pending: can't happen
            // without a give-up race; count it as a duplicate
            self.stats.duplicate += 1;
            return;
        } else {
            self.stats.received += 1;
        }
        let gap = diff(seq, self.max_seq);
        if gap > 1 {
            let n = (gap - 1) as u32;
            if n > self.cfg.max_gap {
                // too far to recover: give the whole gap up
                self.errors.push(format!("sequence jump of {} after {}", n, self.max_seq));
                self.stats.lost += n as u64;
                self.stats.unrecovered += n as u64;
                for i in 1..=n {
                    let s = self.max_seq.wrapping_add(i);
                    self.missing.insert(s, Missing { t_seen: now, t_nack: now, gave_up: true });
                }
            } else {
                let new: Vec<u32> = (1..=n).map(|i| self.max_seq.wrapping_add(i)).collect();
                for &s in &new {
                    self.missing.insert(s, Missing { t_seen: now, t_nack: now, gave_up: false });
                }
                self.stats.lost += n as u64;
                self.send_nacks(&new, now);
            }
        }
        if gap > 0 {
            self.max_seq = seq;
        }
        self.pending.insert(seq, payload.to_vec());
        self.flush(now);
    }

    fn send_nacks(&mut self, seqs: &[u32], now: u64) {
        let ranges = proto::seq_ranges(seqs);
        for cmd in proto::nack_cmds(&ranges) {
            let r: Vec<(u32, u32)> = cmd
                .split(' ')
                .skip(1)
                .collect::<Vec<_>>()
                .chunks(2)
                .map(|c| (c[0].parse().unwrap(), c[1].parse().unwrap()))
                .collect();
            self.outstanding.push_back((now, r));
            self.nacks.push(cmd);
            self.stats.nack_requests += 1;
        }
        self.stats.nack_datagrams += seqs.len() as u64;
        while self.outstanding.len() > 256 {
            self.outstanding.pop_front();
        }
    }

    fn give_up(&mut self, s: u32) {
        if self.given_up.insert(s) {
            self.given_up_order.push_back(s);
            if self.given_up_order.len() > 1 << 17 {
                if let Some(o) = self.given_up_order.pop_front() {
                    self.given_up.remove(&o);
                }
            }
        }
    }

    /// Write out what is in order; skip given-up datagrams.
    fn flush(&mut self, _now: u64) {
        loop {
            let s = self.next_seq;
            if let Some(p) = self.pending.remove(&s) {
                self.out.push(p);
                self.stats.delivered += 1;
            } else if self.missing.get(&s).map(|m| m.gave_up).unwrap_or(false) {
                self.missing.remove(&s);
                self.give_up(s);
            } else {
                return;
            }
            self.next_seq = s.wrapping_add(1);
        }
    }

    /// Re-NACK what is still missing every retry interval; give up after give_up_us.
    pub fn tick(&mut self, now: u64) {
        let mut again = Vec::new();
        let mut newly_given_up = 0;
        for (&s, m) in self.missing.iter_mut() {
            if m.gave_up {
                continue;
            }
            if now.saturating_sub(m.t_seen) >= self.cfg.give_up_us {
                m.gave_up = true;
                newly_given_up += 1;
            } else if now.saturating_sub(m.t_nack) >= self.cfg.retry_us {
                m.t_nack = now;
                again.push(s);
            }
        }
        self.stats.unrecovered += newly_given_up;
        if !again.is_empty() {
            let base = self.next_seq;
            again.sort_by_key(|&s| s.wrapping_sub(base));
            self.send_nacks(&again, now);
        }
        while let Some(&(t, _)) = self.outstanding.front() {
            if now.saturating_sub(t) > 250_000 {
                self.outstanding.pop_front();
            } else {
                break;
            }
        }
        self.flush(now);
    }

    /// A reply from the control port to one of our NACKs (`ok nack queued=N expired=M`, or an
    /// error). Replies aren't tagged; `expired` is acted on only when exactly one request is
    /// outstanding, so it is unambiguous: the board's window is the newest datagrams, so the
    /// expired ones are the oldest (first) of that request.
    pub fn nack_reply(&mut self, r: &Reply, now: u64) {
        self.stats.nack_replies += 1;
        let Some((_queued, expired)) = r.nack_info() else {
            if self.errors.len() < 20 {
                self.errors.push(format!("nack reply: {}", r.text));
            }
            self.outstanding.pop_front();
            return;
        };
        let single = self.outstanding.len() == 1;
        let Some((_, ranges)) = self.outstanding.pop_front() else { return };
        if expired == 0 || !single {
            return;
        }
        let mut left = expired;
        let mut n = 0;
        'outer: for (f, c) in ranges {
            for i in 0..c {
                if left == 0 {
                    break 'outer;
                }
                left -= 1;
                let s = f.wrapping_add(i);
                if let Some(m) = self.missing.get_mut(&s) {
                    if !m.gave_up {
                        m.gave_up = true;
                        n += 1;
                    }
                }
            }
        }
        self.stats.unrecovered += n;
        self.stats.expired += n;
        self.flush(now);
    }

    /// Stop accepting new sequence numbers (end of a recording): only the gaps up to the
    /// highest one seen are still filled.
    pub fn stop_at(&mut self) {
        if self.stream_id.is_some() {
            self.cutoff = Some(self.max_seq);
        }
    }

    /// Nothing missing or held back.
    pub fn done(&self) -> bool {
        self.missing.is_empty() && self.pending.is_empty()
    }

    /// Give up on everything still missing and write out what is held.
    pub fn finish(&mut self, now: u64) {
        for m in self.missing.values_mut() {
            if !m.gave_up {
                m.gave_up = true;
                self.stats.unrecovered += 1;
            }
        }
        self.flush(now);
        // anything pending beyond missing numbers that were never registered (can't happen)
        if !self.pending.is_empty() {
            let base = self.next_seq;
            let mut rest: Vec<u32> = self.pending.keys().copied().collect();
            rest.sort_by_key(|&s| s.wrapping_sub(base));
            for s in rest {
                let p = self.pending.remove(&s).unwrap();
                self.out.push(p);
                self.stats.delivered += 1;
            }
        }
    }

    pub fn summary(&self) -> String {
        let s = &self.stats;
        let exp = self.expected();
        format!(
            "rtx: received {} datagrams, lost {} ({} NACK requests for {} datagrams), recovered {}, \
             UNRECOVERED {} (expired at the board {}), duplicate {}, late {}, other stream {}, bad {}; \
             re-sends received {}; max recovery {} ms; delivered {} of {} ({:.4} %){}",
            s.received, s.lost, s.nack_requests, s.nack_datagrams, s.recovered, s.unrecovered,
            s.expired, s.duplicate, s.late, s.other_stream, s.bad, s.retx_received,
            s.max_recovery_us / 1000, s.delivered, exp,
            if exp > 0 { 100.0 * s.delivered as f64 / exp as f64 } else { 0.0 },
            if s.stream_switches > 0 { format!("; stream restarted {} time(s)", s.stream_switches) } else { String::new() })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn chance(&mut self, p: f64) -> bool {
            (self.next() % 1_000_000) as f64 / 1e6 < p
        }
    }

    fn dgram(seq: u32, sid: u32, retx: bool) -> Vec<u8> {
        let mut d = Vec::with_capacity(HDR_LEN + 1316);
        d.extend_from_slice(&MAGIC.to_be_bytes());
        d.push(1);
        d.push(retx as u8);
        d.extend_from_slice(&16u16.to_be_bytes());
        d.extend_from_slice(&seq.to_be_bytes());
        d.extend_from_slice(&sid.to_be_bytes());
        for k in 0..7u32 {
            let mut p = [0u8; 188];
            p[0] = 0x47;
            p[4..8].copy_from_slice(&seq.to_be_bytes());
            p[8..12].copy_from_slice(&k.to_be_bytes());
            d.extend_from_slice(&p);
        }
        d
    }

    fn seq_of(ts: &[u8]) -> u32 {
        u32::from_be_bytes([ts[4], ts[5], ts[6], ts[7]])
    }

    #[test]
    fn header() {
        let d = dgram(1041, 0xABCD, true);
        let h = parse_header(&d).unwrap();
        assert_eq!(h, Header { version: 1, flags: 1, hlen: 16, seq: 1041, stream_id: 0xABCD });
        let mut bad = d.clone();
        bad[0] = b'X';
        assert!(parse_header(&bad).is_none());
        let mut v2 = d.clone();
        v2[4] = 2;
        assert!(parse_header(&v2).is_none());
        let mut long = d.clone();
        long[7] = 20; // a longer header: skipped
        assert_eq!(parse_header(&long).unwrap().hlen, 20);
        assert!(parse_header(&d[..10]).is_none());
    }

    /// protocol.md's wire example: 1040, 1042 -> `nack 1041 1`, then the re-send.
    #[test]
    fn wire_example() {
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(1040, 7, false), 0);
        assert_eq!(r.take_output().len(), 1);
        r.datagram(&dgram(1042, 7, false), 100);
        assert!(r.take_output().is_empty());
        assert_eq!(r.take_nacks(), vec!["nack 1041 1"]);
        r.nack_reply(&Reply::parse(b"ok nack queued=1 expired=0"), 200);
        r.datagram(&dgram(1041, 7, true), 300);
        let o = r.take_output();
        assert_eq!(o.iter().map(|p| seq_of(p)).collect::<Vec<_>>(), vec![1041, 1042]);
        assert_eq!(r.stats.recovered, 1);
        assert_eq!(r.stats.lost, 1);
        assert!(r.done());
    }

    #[test]
    fn start_slack_nacks_the_first_ones() {
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(3, 7, false), 0);
        assert_eq!(r.take_nacks(), vec!["nack 0 3"]);
        // a stream joined late (high first number): no NACK for the earlier ones
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(100_000, 7, false), 0);
        assert!(r.take_nacks().is_empty());
        assert_eq!(r.take_output().len(), 1);
    }

    #[test]
    fn retry_give_up_and_late() {
        let cfg = Config { retry_us: 40_000, give_up_us: 1_500_000, ..Config::default() };
        let mut r = Rtx::new(cfg);
        r.datagram(&dgram(0, 1, false), 0);
        r.datagram(&dgram(2, 1, false), 1000);
        assert_eq!(r.take_nacks().len(), 1);
        r.tick(30_000);
        assert!(r.take_nacks().is_empty());
        r.tick(41_000);
        assert_eq!(r.take_nacks(), vec!["nack 1 1"]);
        let mut n = 1;
        let mut t = 41_000;
        while t < 1_600_000 {
            t += 5_000;
            r.tick(t);
            n += r.take_nacks().len();
        }
        assert!((30..=40).contains(&n), "re-NACKs {}", n);
        assert_eq!(r.stats.unrecovered, 1);
        let o = r.take_output();
        assert_eq!(o.iter().map(|p| seq_of(p)).collect::<Vec<_>>(), vec![0, 2]);
        r.datagram(&dgram(1, 1, true), t + 1);
        assert_eq!(r.stats.late, 1);
        r.datagram(&dgram(2, 1, false), t + 2);
        assert_eq!(r.stats.duplicate, 1);
        assert!(r.done());
    }

    #[test]
    fn expired_reply_gives_up_at_once() {
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(10, 1, false), 0);
        r.take_nacks();
        r.nack_reply(&Reply::parse(b"ok nack queued=0 expired=0"), 10); // for `nack 0 10`
        r.datagram(&dgram(20, 1, false), 100);
        assert_eq!(r.take_nacks(), vec!["nack 11 9"]);
        // board: the first 4 of 11..19 are outside the window
        r.nack_reply(&Reply::parse(b"ok nack queued=5 expired=4"), 200);
        assert_eq!(r.stats.expired, 4);
        assert_eq!(r.missing_count(), 10 + 5);
        // ambiguous (two outstanding): ignored
        r.tick(50_000);
        r.datagram(&dgram(30, 1, false), 50_001);
        r.nack_reply(&Reply::parse(b"ok nack queued=0 expired=9"), 50_002);
        assert_eq!(r.stats.expired, 4);
    }

    #[test]
    fn stream_id_and_garbage() {
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(0, 1, false), 0);
        r.datagram(&dgram(1, 2, false), 1);
        assert_eq!(r.stats.other_stream, 1);
        r.datagram(&[0u8; 40], 2);
        let mut odd = dgram(1, 1, false);
        odd.truncate(16 + 100);
        r.datagram(&odd, 3);
        assert_eq!(r.stats.bad, 2);
        assert_eq!(r.take_output().len(), 1);
    }

    #[test]
    fn restarted_stream_takes_over() {
        let mut r = Rtx::new(Config::default());
        r.datagram(&dgram(0, 1, false), 0);
        r.datagram(&dgram(2, 1, false), 1000);
        r.take_nacks();
        r.datagram(&dgram(0, 2, false), 100_000); // straggler window: ignored
        assert_eq!(r.stats.other_stream, 1);
        r.datagram(&dgram(1, 2, false), 400_000); // stream 1 silent for 399 ms: switch
        assert_eq!(r.stats.stream_switches, 1);
        assert_eq!(r.take_nacks(), vec!["nack 0 1"]);
        r.datagram(&dgram(0, 2, true), 401_000);
        let o: Vec<u32> = r.take_output().iter().map(|p| seq_of(p)).collect();
        assert_eq!(o, vec![0, 2, 0, 1]);
        assert_eq!(r.stats.unrecovered, 1); // stream 1's seq 1
        r.datagram(&dgram(5, 1, false), 402_000); // old stream: ignored now
        assert_eq!(r.stats.other_stream, 2);
    }

    #[test]
    fn huge_jump_is_not_nacked() {
        let mut r = Rtx::new(Config { max_gap: 1000, ..Config::default() });
        r.datagram(&dgram(0, 1, false), 0);
        r.datagram(&dgram(5000, 1, false), 1);
        assert!(r.take_nacks().is_empty());
        assert_eq!(r.stats.unrecovered, 4999);
        let o = r.take_output();
        assert_eq!(o.len(), 2);
        assert!(r.done());
    }

    #[test]
    fn wraps_at_2_32() {
        let mut r = Rtx::new(Config::default());
        let s0 = u32::MAX - 4;
        r.datagram(&dgram(s0, 1, false), 0);
        for s in [s0 + 1, s0 + 3, 1, 2] {
            r.datagram(&dgram(s, 1, false), 1);
        }
        assert_eq!(r.take_nacks(), vec![format!("nack {} 1", s0 + 2), format!("nack {} 1 0 1", u32::MAX)]);
        r.datagram(&dgram(0, 1, true), 2);
        r.datagram(&dgram(s0 + 2, 1, true), 3);
        r.datagram(&dgram(u32::MAX, 1, true), 4);
        let o: Vec<u32> = r.take_output().iter().map(|p| seq_of(p)).collect();
        assert_eq!(o, vec![s0, s0 + 1, s0 + 2, s0 + 3, u32::MAX, 0, 1, 2]);
        assert!(r.done());
    }

    /// A simulated board and link: loss of first sends, re-sends and NACKs, duplication and
    /// local reordering; the output must be every datagram, in order, once.
    fn simulate(seed: u64, n: u32, loss: f64, nack_loss: f64, dup: f64, reorder: f64) -> Rtx {
        let mut rng = Rng(seed);
        let mut r = Rtx::new(Config::default());
        let sid = 0x55AA;
        let mut wire: VecDeque<(u64, Vec<u8>)> = VecDeque::new(); // (arrival time, datagram)
        let mut out = Vec::new();
        let mut t: u64 = 0;
        let mut next = 0u32;
        let mut resend: VecDeque<(u64, u32)> = VecDeque::new();
        while out.len() < n as usize && t < 60_000_000 {
            t += 1000; // 1 ms steps
            // board sends ~4 datagrams/ms
            for _ in 0..4 {
                if next < n {
                    if !rng.chance(loss) {
                        let at = t + 200 + if rng.chance(reorder) { rng.next() % 3000 } else { 0 };
                        wire.push_back((at, dgram(next, sid, false)));
                        if rng.chance(dup) {
                            wire.push_back((at + 500, dgram(next, sid, false)));
                        }
                    }
                    next += 1;
                }
            }
            while let Some(&(at, s)) = resend.front() {
                if at > t {
                    break;
                }
                resend.pop_front();
                if !rng.chance(loss) {
                    wire.push_back((t + 200, dgram(s, sid, true)));
                }
            }
            // deliver what has arrived
            let mut later = VecDeque::new();
            while let Some((at, d)) = wire.pop_front() {
                if at <= t {
                    r.datagram(&d, t);
                } else {
                    later.push_back((at, d));
                }
            }
            wire = later;
            if t % 5000 == 0 {
                r.tick(t);
            }
            for cmd in r.take_nacks() {
                if rng.chance(nack_loss) {
                    continue;
                }
                let w: Vec<u32> = cmd.split(' ').skip(1).map(|x| x.parse().unwrap()).collect();
                for c in w.chunks(2) {
                    for i in 0..c[1] {
                        resend.push_back((t + 300, c[0] + i));
                    }
                }
                r.nack_reply(&Reply::parse(b"ok nack queued=1 expired=0"), t);
            }
            for p in r.take_output() {
                out.push(seq_of(&p));
            }
            if next == n && wire.is_empty() && resend.is_empty() {
                r.stop_at();
            }
        }
        r.finish(t);
        for p in r.take_output() {
            out.push(seq_of(&p));
        }
        assert_eq!(out, (0..n).collect::<Vec<_>>(), "seed {}", seed);
        r
    }

    #[test]
    fn simulated_loss() {
        let r = simulate(1, 20_000, 0.02, 0.0, 0.0, 0.0);
        assert!(r.stats.lost > 300 && r.stats.recovered == r.stats.lost, "{:?}", r.stats);
        assert_eq!(r.stats.unrecovered, 0);
    }

    #[test]
    fn simulated_loss_nack_loss_dup_reorder() {
        for seed in 2..6 {
            let r = simulate(seed, 10_000, 0.05, 0.2, 0.01, 0.01);
            assert_eq!(r.stats.unrecovered, 0, "{:?}", r.stats);
            assert!(r.stats.duplicate > 0);
            assert_eq!(r.stats.delivered, 10_000);
        }
    }
}
