//! Just enough MPEG-TS (ISO/IEC 13818-1) to find the audio sample rate: PAT -> PMT PID,
//! PMT -> the `PMAI` private descriptor (tag 0xE5, docs/protocol.md), plus continuity-counter
//! checking for the statistics. Sections are assumed to fit one packet (the board's do).
//! `PesTail` trims an incomplete PES off the end of a recording.

use std::collections::BTreeMap;

pub const PKT: usize = 188;
pub const PID_PAT: u16 = 0;
pub const PID_NULL: u16 = 0x1FFF;
pub const TAG_PMAI: u8 = 0xE5;

pub fn crc32_mpeg(data: &[u8]) -> u32 {
    let mut c: u32 = 0xFFFF_FFFF;
    for &b in data {
        c ^= (b as u32) << 24;
        for _ in 0..8 {
            c = if c & 0x8000_0000 != 0 { (c << 1) ^ 0x04C1_1DB7 } else { c << 1 };
        }
    }
    c
}

pub fn pid(p: &[u8]) -> u16 {
    (((p[1] & 0x1F) as u16) << 8) | p[2] as u16
}

/// The payload of a packet (after the adaptation field), if any.
pub fn payload(p: &[u8]) -> Option<&[u8]> {
    let afc = (p[3] >> 4) & 3;
    if afc & 1 == 0 {
        return None;
    }
    let mut k = 4;
    if afc & 2 != 0 {
        k = 5 + p[4] as usize;
        if k > PKT {
            return None;
        }
    }
    Some(&p[k..])
}

/// A PSI section starting in this packet (payload_unit_start_indicator set), CRC-checked.
pub fn section(p: &[u8]) -> Option<&[u8]> {
    if p[1] & 0x40 == 0 {
        return None;
    }
    let pl = payload(p)?;
    let ptr = *pl.first()? as usize;
    let sec = pl.get(1 + ptr..)?;
    if sec.len() < 3 {
        return None;
    }
    let len = (((sec[1] & 0x0F) as usize) << 8) | sec[2] as usize;
    let sec = sec.get(..3 + len)?;
    if len < 9 || crc32_mpeg(sec) != 0 {
        return None;
    }
    Some(sec)
}

/// PAT -> PMT PID of the first program (program_number != 0).
pub fn parse_pat(sec: &[u8]) -> Option<u16> {
    if sec[0] != 0 {
        return None;
    }
    let body = &sec[8..sec.len() - 4];
    body.chunks_exact(4).find_map(|e| {
        let prog = u16::from_be_bytes([e[0], e[1]]);
        (prog != 0).then(|| u16::from_be_bytes([e[2], e[3]]) & 0x1FFF)
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pmt {
    pub version: u8,
    pub pcr_pid: u16,
    /// (stream_type, PID, sample rate from a PMAI descriptor)
    pub streams: Vec<(u8, u16, Option<u32>)>,
    /// PMAI found in the program-level descriptors (not where the board puts it; accepted)
    pub program_hz: Option<u32>,
}

impl Pmt {
    /// The audio sample rate: the first stream's PMAI, else a program-level one.
    pub fn audio_hz(&self) -> Option<u32> {
        self.streams.iter().find_map(|s| s.2).or(self.program_hz)
    }
}

fn pmai(desc: &[u8]) -> Option<u32> {
    let mut i = 0;
    let mut hz = None;
    while i + 2 <= desc.len() {
        let (tag, len) = (desc[i], desc[i + 1] as usize);
        let d = desc.get(i + 2..i + 2 + len)?;
        if tag == TAG_PMAI && len >= 8 && &d[..4] == b"PMAI" {
            hz = Some(u32::from_be_bytes([d[4], d[5], d[6], d[7]]));
        }
        i += 2 + len;
    }
    hz
}

/// A PMT section (CRC already checked, or check it here with `section_ok`).
pub fn parse_pmt(sec: &[u8]) -> Option<Pmt> {
    if sec.len() < 16 || sec[0] != 2 {
        return None;
    }
    let version = (sec[5] >> 1) & 0x1F;
    let pcr_pid = u16::from_be_bytes([sec[8], sec[9]]) & 0x1FFF;
    let pil = (u16::from_be_bytes([sec[10], sec[11]]) & 0xFFF) as usize;
    let end = sec.len() - 4;
    let program_hz = pmai(sec.get(12..12 + pil)?);
    let mut i = 12 + pil;
    let mut streams = Vec::new();
    while i + 5 <= end {
        let st = sec[i];
        let epid = u16::from_be_bytes([sec[i + 1], sec[i + 2]]) & 0x1FFF;
        let eil = (u16::from_be_bytes([sec[i + 3], sec[i + 4]]) & 0xFFF) as usize;
        let desc = sec.get(i + 5..i + 5 + eil)?;
        streams.push((st, epid, pmai(desc)));
        i += 5 + eil;
    }
    Some(Pmt { version, pcr_pid, streams, program_hz })
}

/// Follows PAT/PMT and continuity counters over a stream of TS packets.
pub struct Tracker {
    cc: Vec<i8>, // last CC per PID, -1 = none
    pub packets: u64,
    pub bad_sync: u64,
    pub cc_errors: u64,
    /// CC errors per PID
    pub cc_errors_by_pid: BTreeMap<u16, u64>,
    pub pmt_pid: Option<u16>,
    pub pmt: Option<Pmt>,
    /// the last PAT packet (to prepend to a new output segment)
    pub last_pat: Option<[u8; PKT]>,
}

impl Default for Tracker {
    fn default() -> Self {
        Tracker { cc: vec![-1; 8192], packets: 0, bad_sync: 0, cc_errors: 0,
                  cc_errors_by_pid: BTreeMap::new(), pmt_pid: None,
                  pmt: None, last_pat: None }
    }
}

impl Tracker {
    /// One 188-byte packet. Returns the PMT if this packet carries a PMT whose version or
    /// audio rate differs from the previous one.
    pub fn packet(&mut self, p: &[u8]) -> Option<Pmt> {
        self.packets += 1;
        if p.len() != PKT || p[0] != 0x47 {
            self.bad_sync += 1;
            return None;
        }
        let pid = pid(p);
        if pid == PID_NULL {
            return None;
        }
        // continuity counter: +1 per packet with payload; adaptation-only keeps it;
        // the discontinuity_indicator resets the expectation
        let has_payload = p[3] & 0x10 != 0;
        let disc = p[3] & 0x20 != 0 && p[4] > 0 && p[5] & 0x80 != 0;
        let cc = (p[3] & 0xF) as i8;
        let last = self.cc[pid as usize];
        if last >= 0 && !disc {
            let want = if has_payload { (last + 1) & 0xF } else { last };
            if cc != want {
                self.cc_errors += 1;
                *self.cc_errors_by_pid.entry(pid).or_default() += 1;
            }
        }
        self.cc[pid as usize] = cc;

        if pid == PID_PAT {
            if let Some(sec) = section(p) {
                if let Some(pp) = parse_pat(sec) {
                    self.pmt_pid = Some(pp);
                    let mut b = [0u8; PKT];
                    b.copy_from_slice(p);
                    self.last_pat = Some(b);
                }
            }
            return None;
        }
        if Some(pid) == self.pmt_pid {
            if let Some(pmt) = section(p).and_then(parse_pmt) {
                let changed = match &self.pmt {
                    None => true,
                    Some(o) => o.version != pmt.version || o.audio_hz() != pmt.audio_hz(),
                };
                self.pmt = Some(pmt.clone());
                if changed {
                    return Some(pmt);
                }
            }
        }
        None
    }
}

/// Holds back the TS from the start of any PES that is not complete yet, so that a recording
/// can end on a PES boundary: `finish` drops the packets of a PES the stream was cut in (and
/// any later packets on its PID), which ffmpeg would otherwise decode as one invalid frame
/// ("s302m frame has invalid header", or a truncated last video frame). A PES with a length
/// counts as complete once PES_packet_length + 6 bytes have arrived; one with length 0
/// (unbounded: video) when the next PES starts on its PID, so the video frame in progress is
/// held back (up to one frame). A PES that lost packets mid-stream is released when the next
/// one starts on its PID (not ours to fix).
#[derive(Default)]
pub struct PesTail {
    held: Vec<u8>,
    /// bytes at the front of `held` already passed on
    start: usize,
    /// stream offset of held[0]
    base: u64,
    /// PES in progress: (PID, bytes still missing (MAX: unbounded), stream offset of its
    /// first packet)
    pending: Vec<(u16, usize, u64)>,
    /// packets dropped by `finish`
    pub trimmed_packets: u64,
}

impl PesTail {
    /// Whole TS packets in; returns what can be passed on now (everything before the first
    /// packet of the oldest incomplete PES).
    pub fn push(&mut self, data: &[u8]) -> Vec<u8> {
        for p in data.chunks(PKT) {
            self.packet(p);
        }
        let end = self.base + self.held.len() as u64;
        let cut = self.pending.iter().map(|e| e.2).min().unwrap_or(end);
        let cut = (cut - self.base) as usize;
        let out = self.held[self.start..cut].to_vec();
        self.start = cut;
        if self.start >= 1 << 16 && self.start * 2 >= self.held.len() {
            self.held.drain(..self.start);
            self.base += self.start as u64;
            self.start = 0;
        }
        out
    }

    fn packet(&mut self, p: &[u8]) {
        if p.len() == PKT && p[0] == 0x47 {
            let pid = pid(p);
            let pl = if pid == PID_PAT || pid == PID_NULL { None } else { payload(p) };
            if let Some(pl) = pl {
                let i = self.pending.iter().position(|e| e.0 == pid);
                if p[1] & 0x40 != 0 {
                    if let Some(i) = i {
                        self.pending.swap_remove(i); // unbounded, or cut short by loss: release
                    }
                    if pl.len() >= 6 && pl[..3] == [0, 0, 1] {
                        let len = u16::from_be_bytes([pl[4], pl[5]]) as usize;
                        let at = self.base + self.held.len() as u64;
                        if len == 0 {
                            self.pending.push((pid, usize::MAX, at));
                        } else if len + 6 > pl.len() {
                            self.pending.push((pid, len + 6 - pl.len(), at));
                        }
                    }
                } else if let Some(i) = i {
                    let e = &mut self.pending[i];
                    if e.1 != usize::MAX {
                        e.1 = e.1.saturating_sub(pl.len());
                        if e.1 == 0 {
                            self.pending.swap_remove(i);
                        }
                    }
                }
            }
        }
        self.held.extend_from_slice(p);
    }

    /// End of the recording: everything held except, for each incomplete PES, its packets
    /// and the later ones on its PID.
    pub fn finish(&mut self) -> Vec<u8> {
        let held = std::mem::take(&mut self.held);
        let mut out = Vec::with_capacity(held.len() - self.start);
        for (k, p) in held[self.start..].chunks(PKT).enumerate() {
            let at = self.base + (self.start + k * PKT) as u64;
            if p.len() == PKT && self.pending.iter().any(|e| e.0 == pid(p) && at >= e.2) {
                self.trimmed_packets += 1;
            } else {
                out.extend_from_slice(p);
            }
        }
        self.base += held.len() as u64;
        self.start = 0;
        self.pending.clear();
        out
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    fn pad(mut v: Vec<u8>) -> Vec<u8> {
        v.resize(PKT, 0xFF);
        v
    }

    /// The PAT and PMT packets of a pumphost stream at 44.1 kHz (`pumphost file`, the
    /// board's mux code), as fixtures.
    pub fn board_pat() -> Vec<u8> {
        pad(hex("474000100000b00d0001c100000001f0002ab104b2"))
    }
    pub fn board_pmt_44k() -> Vec<u8> {
        pad(hex("475000100002b0220001c10000e101f00006e101f010050442535344e508504d41490000ac44ae83e6c6"))
    }

    /// A PMT packet like the board's, with the given version, rate and CC.
    pub fn make_pmt(version: u8, hz: u32, cc: u8) -> Vec<u8> {
        let mut sec = vec![0x02, 0xB0, 0, 0x00, 0x01, 0xC1 | (version << 1), 0, 0, 0xE1, 0x01,
                           0xF0, 0x00, 0x06, 0xE1, 0x01, 0xF0, 0x10, 0x05, 0x04];
        sec.extend_from_slice(b"BSSD");
        sec.extend_from_slice(&[0xE5, 0x08]);
        sec.extend_from_slice(b"PMAI");
        sec.extend_from_slice(&hz.to_be_bytes());
        let len = sec.len() - 3 + 4;
        sec[2] = len as u8;
        let crc = crc32_mpeg(&sec);
        sec.extend_from_slice(&crc.to_be_bytes());
        let mut p = vec![0x47, 0x50, 0x00, 0x10 | (cc & 0xF), 0x00];
        p.extend_from_slice(&sec);
        pad(p)
    }

    #[test]
    fn board_fixture() {
        let pat = board_pat();
        assert_eq!(parse_pat(section(&pat).unwrap()), Some(0x1000));
        let pmt = parse_pmt(section(&board_pmt_44k()).unwrap()).unwrap();
        assert_eq!(pmt.version, 0);
        assert_eq!(pmt.pcr_pid, 0x101);
        assert_eq!(pmt.streams, vec![(0x06, 0x101, Some(44100))]);
        assert_eq!(pmt.audio_hz(), Some(44100));
        // our builder makes the same bytes
        assert_eq!(make_pmt(0, 44100, 0), board_pmt_44k());
    }

    #[test]
    fn crc_and_garbage() {
        let mut p = board_pmt_44k();
        p[30] ^= 1;
        assert!(section(&p).is_none());
        let mut p = board_pmt_44k();
        p[7] = 0xFF; // section_length beyond the packet
        assert!(section(&p).is_none());
        assert!(parse_pmt(&[2u8; 10]).is_none());
        // the first PMT after a PAT is reported
        let mut t = Tracker::default();
        t.packet(&board_pat());
        let mut q = board_pmt_44k();
        q[3] = 0x10;
        assert!(t.packet(&q).is_some());
    }

    #[test]
    fn tracker_rates_and_cc() {
        let mut t = Tracker::default();
        // PMT before PAT is not recognised
        assert!(t.packet(&make_pmt(0, 48000, 0)).is_none());
        assert!(t.packet(&board_pat()).is_none());
        let p = t.packet(&make_pmt(0, 48000, 1)).unwrap();
        assert_eq!(p.audio_hz(), Some(48000));
        assert!(t.packet(&make_pmt(0, 48000, 2)).is_none()); // repeat: no event
        let p = t.packet(&make_pmt(1, 44100, 3)).unwrap();    // rate change, version + 1
        assert_eq!(p.audio_hz(), Some(44100));
        assert_eq!(t.cc_errors, 0);
        t.packet(&make_pmt(1, 44100, 5)); // CC jump 3 -> 5
        assert_eq!(t.cc_errors, 1);
        let mut bad = make_pmt(1, 44100, 6);
        bad[0] = 0x46;
        t.packet(&bad);
        assert_eq!(t.bad_sync, 1);
        let null = pad(vec![0x47, 0x1F, 0xFF, 0x10]);
        t.packet(&null);
        t.packet(&null);
        assert_eq!(t.cc_errors, 1);
        assert_eq!(t.packets, 9);
    }

    /// A PES on PID 0x101 of `n` payload bytes after the 6-byte PES start, as TS packets
    /// (184 bytes of payload each; the last one padded by an adaptation field).
    fn pes_packets(n: usize, cc0: u8) -> Vec<Vec<u8>> {
        let mut pes = vec![0, 0, 1, 0xBD];
        pes.extend_from_slice(&(n as u16).to_be_bytes());
        pes.resize(6 + n, 0x55);
        pes.chunks(184).enumerate().map(|(i, c)| {
            let mut p = vec![0x47, if i == 0 { 0x41 } else { 0x01 }, 0x01, 0x10 | ((cc0 + i as u8) & 0xF)];
            if c.len() < 184 {
                p[3] |= 0x20;
                let al = 183 - c.len();
                p.push(al as u8);
                if al > 0 {
                    p.push(0);
                    p.resize(5 + al, 0xFF);
                }
            }
            p.extend_from_slice(c);
            assert_eq!(p.len(), PKT);
            p
        }).collect()
    }

    #[test]
    fn pes_tail_trims_incomplete_last_pes() {
        let null = pad(vec![0x47, 0x1F, 0xFF, 0x10]);
        let a = pes_packets(1342, 0); // 8 packets, like a 192-sample 302M block
        let b = pes_packets(1342, 8);
        assert_eq!(a.len(), 8);
        let mut t = PesTail::default();
        let mut out = Vec::new();
        // PAT, A (complete), B's first 3 packets with a null and the PAT between
        let mut input = vec![board_pat()];
        input.extend(a.iter().cloned());
        input.push(b[0].clone());
        input.push(null.clone());
        input.push(b[1].clone());
        input.push(board_pat());
        input.push(b[2].clone());
        for d in input.chunks(7) {
            out.extend(t.push(&d.concat()));
        }
        // released: everything up to B's first packet
        let mut want = vec![board_pat()];
        want.extend(a.iter().cloned());
        assert_eq!(out, want.concat());
        out.extend(t.finish());
        want.push(null.clone());
        want.push(board_pat());
        assert_eq!(out, want.concat());
        assert_eq!(t.trimmed_packets, 3);

        // B completed: nothing trimmed
        let mut t = PesTail::default();
        let mut out = t.push(&[a.concat(), b.concat()].concat());
        out.extend(t.finish());
        assert_eq!(out, [a.concat(), b.concat()].concat());
        assert_eq!(t.trimmed_packets, 0);

        // a PES that lost its tail mid-stream is released when the next one starts
        let mut t = PesTail::default();
        let out = t.push(&[a[..5].concat(), b.concat()].concat());
        assert_eq!(out, [a[..5].concat(), b.concat()].concat());
    }

    /// A video PES (stream_id 0xE0, PES_packet_length 0) on PID 0x100 of `n` bytes.
    fn video_pes(n: usize, cc0: u8) -> Vec<Vec<u8>> {
        let mut pes = vec![0, 0, 1, 0xE0, 0, 0];
        pes.resize(6 + n, 0x77);
        pes.chunks(184).enumerate().map(|(i, c)| {
            let mut p = vec![0x47, if i == 0 { 0x41 } else { 0x01 }, 0x00, 0x10 | ((cc0 + i as u8) & 0xF)];
            p.extend_from_slice(c);
            p.resize(PKT, 0x77);
            p
        }).collect()
    }

    #[test]
    fn pes_tail_holds_unbounded_video_pes() {
        let a = pes_packets(1342, 0);
        let v1 = video_pes(184 * 5 - 6, 0);
        let v2 = video_pes(184 * 3 - 6, 5);
        let mut t = PesTail::default();
        // v1, audio interleaved, v2 starts: v1 is complete
        let mut out = t.push(&[v1[..3].concat(), a[..4].concat()].concat());
        assert!(out.is_empty());
        out.extend(t.push(&[v1[3..].concat(), a[4..].concat(), v2[..2].concat()].concat()));
        assert_eq!(out, [v1[..3].concat(), a[..4].concat(), v1[3..].concat(), a[4..].concat()].concat());
        // the end cuts v2 (its end is unknown): dropped
        let fin = t.finish();
        assert!(fin.is_empty());
        assert_eq!(t.trimmed_packets, 2);
    }

    #[test]
    fn pes_tail_long_stream_compacts() {
        // many complete audio PESs through small pushes: nothing held, offsets stay right
        let mut t = PesTail::default();
        let mut total = 0;
        for k in 0..400u32 {
            let pes = pes_packets(1342, (k * 8) as u8);
            for d in pes.chunks(3) {
                total += t.push(&d.concat()).len();
            }
        }
        let b = pes_packets(1342, 0);
        total += t.push(&b[..2].concat()).len();
        assert_eq!(total, 400 * 8 * PKT);
        assert!(t.finish().is_empty());
        assert_eq!(t.trimmed_packets, 2);
    }

    #[test]
    fn program_level_pmai() {
        let mut sec = vec![0x02, 0xB0, 0, 0x00, 0x01, 0xC1, 0, 0, 0xE1, 0x01, 0xF0, 0x0A, 0xE5, 0x08];
        sec.extend_from_slice(b"PMAI");
        sec.extend_from_slice(&32000u32.to_be_bytes());
        sec.extend_from_slice(&[0x06, 0xE1, 0x01, 0xF0, 0x00]);
        let len = sec.len() + 1;
        sec[2] = len as u8;
        let crc = crc32_mpeg(&sec);
        sec.extend_from_slice(&crc.to_be_bytes());
        let pmt = parse_pmt(&sec).unwrap();
        assert_eq!(pmt.audio_hz(), Some(32000));
        assert_eq!(pmt.streams, vec![(0x06, 0x101, None)]);
    }
}
