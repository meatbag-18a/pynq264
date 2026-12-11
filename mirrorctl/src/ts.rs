//! Just enough MPEG-TS (ISO/IEC 13818-1) to find the audio sample rate: PAT -> PMT PID,
//! PMT -> the `PMAI` private descriptor (tag 0xE5, docs/protocol.md), plus continuity-counter
//! checking for the statistics. Sections are assumed to fit one packet (the board's do).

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
fn payload(p: &[u8]) -> Option<&[u8]> {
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
fn section(p: &[u8]) -> Option<&[u8]> {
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
    pub pmt_pid: Option<u16>,
    pub pmt: Option<Pmt>,
    /// the last PAT packet (to prepend to a new output segment)
    pub last_pat: Option<[u8; PKT]>,
}

impl Default for Tracker {
    fn default() -> Self {
        Tracker { cc: vec![-1; 8192], packets: 0, bad_sync: 0, cc_errors: 0, pmt_pid: None,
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
