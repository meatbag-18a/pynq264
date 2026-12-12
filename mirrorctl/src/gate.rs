//! Start of an output file on an IDR. The first file of a recording starts at the first
//! video access unit that is a random access point (adaptation field random_access_indicator,
//! or an IDR slice in the PES) and carries an SPS, which the gate parses for the colour tags.
//! Everything before it is dropped; the last PAT and PMT go in front, and every other PID
//! starts at its next PES start (no partial audio PES at the front).
//!
//! A later file (new segment at an audio rate change) keeps all its audio: only its video is
//! dropped until the next IDR, so audio stays continuous across files.
//!
//! Streams without H.264 (stream_type 0x1B) in the PMT pass unchanged once the PMT is seen.

use crate::h264::{self, VideoInfo, NAL_IDR, NAL_SPS};
use crate::ts::{parse_pat, parse_pmt, payload, pid, section, PID_NULL, PID_PAT, PKT};

pub const STREAM_TYPE_H264: u8 = 0x1B;

/// Give up collecting an access unit that has no SPS + IDR after this many bytes.
const MAX_AU: usize = 16 << 20;
/// Bytes held before the PMT is seen (more: pass them on and stop looking).
const MAX_UNDECIDED: usize = 32 << 20;

pub struct VideoGate {
    /// first file: drop everything until the IDR (else: only video)
    whole: bool,
    pub pmt_pid: Option<u16>,
    /// None until a PMT is seen; Some(None): no H.264 in the program
    video_pid: Option<Option<u16>>,
    last_pat: Option<Vec<u8>>,
    last_pmt: Option<Vec<u8>>,
    /// packets before the PMT (whole mode), or from the IDR PES start while collecting
    held: Vec<u8>,
    collecting: bool,
    /// elementary stream bytes of the access unit being collected
    es: Vec<u8>,
    open: bool,
    /// opened at an IDR in whole mode: other PIDs start at their next PES start
    filter: bool,
    /// whole mode, after opening: PIDs that have started (PES start seen)
    started: Vec<bool>,
    pub info: Option<VideoInfo>,
    /// TS packets dropped while waiting for the IDR
    pub dropped: u64,
    /// video PES starts skipped while waiting (frames before the IDR)
    pub skipped_frames: u64,
}

impl VideoGate {
    pub fn new(whole: bool) -> VideoGate {
        VideoGate { whole, pmt_pid: None, video_pid: None, last_pat: None, last_pmt: None,
                    held: Vec::new(), collecting: false, es: Vec::new(), open: false, filter: false,
                    started: vec![false; 8192], info: None, dropped: 0, skipped_frames: 0 }
    }

    /// The stream has H.264 video and the gate is still waiting for an IDR with an SPS.
    pub fn waiting_for_idr(&self) -> bool {
        matches!(self.video_pid, Some(Some(_))) && !self.open
    }

    /// The H.264 PID, once the PMT is known.
    pub fn video_pid(&self) -> Option<u16> {
        self.video_pid.flatten()
    }

    #[cfg(test)]
    pub fn has_video(&self) -> bool {
        matches!(self.video_pid, Some(Some(_)))
    }

    /// Whole TS packets in, what goes to the output out.
    pub fn push(&mut self, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(data.len());
        for p in data.chunks(PKT) {
            self.packet(p, &mut out);
        }
        out
    }

    fn psi(&mut self, p: &[u8], pid: u16) -> bool {
        if pid == PID_PAT {
            if let Some(pp) = section(p).and_then(parse_pat) {
                self.pmt_pid = Some(pp);
                self.last_pat = Some(p.to_vec());
            }
            return true;
        }
        if Some(pid) == self.pmt_pid {
            if let Some(pmt) = section(p).and_then(parse_pmt) {
                let v = pmt.streams.iter().find(|s| s.0 == STREAM_TYPE_H264).map(|s| s.1);
                if self.video_pid.is_none() {
                    self.video_pid = Some(v);
                    if v.is_none() {
                        self.open = true;
                    }
                }
                self.last_pmt = Some(p.to_vec());
            }
            return true;
        }
        false
    }

    fn packet(&mut self, p: &[u8], out: &mut Vec<u8>) {
        if p.len() != PKT || p[0] != 0x47 {
            if self.open || !self.whole {
                out.extend_from_slice(p);
            }
            return;
        }
        let pid = pid(p);
        let was_decided = self.video_pid.is_some();
        let is_psi = self.psi(p, pid);

        if !was_decided && self.video_pid == Some(None) {
            // this PMT says there is no video: what was held goes out as is, then everything
            out.append(&mut self.held);
            out.extend_from_slice(p);
            return;
        }
        if self.open {
            if self.filter && !is_psi && pid != PID_NULL && !self.started[pid as usize] {
                if p[1] & 0x40 == 0 {
                    self.dropped += 1;
                    return;
                }
                self.started[pid as usize] = true;
            }
            out.extend_from_slice(p);
            return;
        }

        // not open: no PMT yet, or waiting for the IDR
        let Some(Some(vpid)) = self.video_pid else {
            if self.whole {
                self.held.extend_from_slice(p);
                if self.held.len() > MAX_UNDECIDED {
                    eprintln!("mirrorctl: no PMT in the first {} MB: recording without waiting for an IDR",
                              MAX_UNDECIDED >> 20);
                    self.video_pid = Some(None);
                    self.open = true;
                    out.append(&mut self.held);
                }
            } else {
                out.extend_from_slice(p);
            }
            return;
        };
        if !was_decided && self.whole {
            // the PMT just arrived: what was held before it is before any IDR we can see
            self.dropped += (self.held.len() / PKT) as u64;
            self.held.clear();
        }

        if pid == vpid {
            let pusi = p[1] & 0x40 != 0;
            if pusi {
                if self.collecting {
                    // the previous AU ended without SPS + IDR: not a start point
                    self.dropped += (self.held.len() / PKT) as u64;
                    self.held.clear();
                    self.es.clear();
                    self.collecting = false;
                }
                if is_idr_start(p) {
                    self.collecting = true;
                    self.es.extend_from_slice(pes_es(p).unwrap_or(&[]));
                } else {
                    self.skipped_frames += 1;
                }
            } else if self.collecting {
                if let Some(pl) = payload(p) {
                    self.es.extend_from_slice(pl);
                }
            }
            if !self.collecting {
                self.dropped += 1;
                return;
            }
            self.held.extend_from_slice(p);
            if self.try_open(out) {
                return;
            }
            if self.es.len() > MAX_AU {
                self.dropped += (self.held.len() / PKT) as u64;
                self.held.clear();
                self.es.clear();
                self.collecting = false;
            }
            return;
        }

        // other PIDs while waiting
        if !self.whole {
            if self.collecting {
                self.held.extend_from_slice(p); // keep the order
            } else {
                out.extend_from_slice(p);
            }
        } else if is_psi || self.collecting {
            if self.collecting {
                self.held.extend_from_slice(p);
            }
        } else {
            self.dropped += 1;
        }
    }

    /// SPS parsed and an IDR slice seen: open, release what was held.
    fn try_open(&mut self, out: &mut Vec<u8>) -> bool {
        let nals = h264::nal_units(&self.es, false);
        let sps = nals.iter().find(|n| h264::nal_type(n) == NAL_SPS).and_then(|n| h264::parse_sps(n));
        let idr = h264::nal_units(&self.es, true).iter().any(|n| h264::nal_type(n) == NAL_IDR);
        let (Some(sps), true) = (sps, idr) else { return false };
        self.info = Some(sps);
        self.open = true;
        self.filter = self.whole;
        self.collecting = false;
        self.es = Vec::new();
        let held = std::mem::take(&mut self.held);
        if self.whole {
            for x in [self.last_pat.clone(), self.last_pmt.clone()].into_iter().flatten() {
                out.extend_from_slice(&x);
            }
            for p in held.chunks(PKT) {
                self.packet(p, out); // open now: applies the per-PID start filter
            }
        } else {
            out.extend_from_slice(&held);
        }
        true
    }
}

/// A video packet that starts a random-access AU: PES start with the adaptation field's
/// random_access_indicator, or an IDR slice / SPS in its first bytes.
pub fn is_idr_start(p: &[u8]) -> bool {
    if p.len() != PKT || p[1] & 0x40 == 0 {
        return false;
    }
    let rai = p[3] & 0x20 != 0 && p[4] > 0 && p[5] & 0x40 != 0;
    rai || pes_es(p).map(|e| {
        h264::nal_units(e, true).iter().any(|n| matches!(h264::nal_type(n), NAL_IDR | NAL_SPS))
    }).unwrap_or(false)
}

/// The PTS (90 kHz, 33 bits) of a packet that starts a PES, if it has one.
pub fn pes_pts(p: &[u8]) -> Option<u64> {
    if p[1] & 0x40 == 0 {
        return None;
    }
    let pl = payload(p)?;
    if pl.len() < 14 || pl[..3] != [0, 0, 1] || pl[7] & 0x80 == 0 {
        return None;
    }
    let b = &pl[9..14];
    Some((((b[0] >> 1) & 7) as u64) << 30 | (b[1] as u64) << 22 | ((b[2] >> 1) as u64) << 15
         | (b[3] as u64) << 7 | (b[4] >> 1) as u64)
}

/// The ES bytes of a packet that starts a PES (after the PES header).
fn pes_es(p: &[u8]) -> Option<&[u8]> {
    let pl = payload(p)?;
    if pl.len() < 9 || pl[..3] != [0, 0, 1] {
        return None;
    }
    pl.get(9 + pl[8] as usize..)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ts::tests::{board_pat, make_pmt};
    use crate::ts::crc32_mpeg;

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    /// The board's PMT with a video stream (0x1B on PID 0x100) in front of the audio.
    fn pmt_with_video(cc: u8) -> Vec<u8> {
        let mut sec = vec![0x02, 0xB0, 0, 0x00, 0x01, 0xC1, 0, 0, 0xE1, 0x01, 0xF0, 0x00,
                           0x1B, 0xE1, 0x00, 0xF0, 0x00,
                           0x06, 0xE1, 0x01, 0xF0, 0x10, 0x05, 0x04];
        sec.extend_from_slice(b"BSSD");
        sec.extend_from_slice(&[0xE5, 0x08]);
        sec.extend_from_slice(b"PMAI");
        sec.extend_from_slice(&48000u32.to_be_bytes());
        sec[2] = (sec.len() - 3 + 4) as u8;
        let crc = crc32_mpeg(&sec);
        sec.extend_from_slice(&crc.to_be_bytes());
        let mut p = vec![0x47, 0x50, 0x00, 0x10 | cc, 0x00];
        p.extend_from_slice(&sec);
        p.resize(PKT, 0xFF);
        p
    }

    /// A video AU as TS packets on PID 0x100: PES (length 0, PTS), with RAI on IDRs.
    fn au(idr: bool, with_rai: bool, n_extra: usize, cc0: u8) -> Vec<Vec<u8>> {
        let mut es = hex("0000000109f0");
        if idr {
            es.extend(hex("000000016742c01eda0280bfe5c05b808080a0000003002000000781e2c5d4"));
            es.extend(hex("0000000168ce3880"));
            es.extend(hex("0000000165888400"));
        } else {
            es.extend(hex("00000001419a0000"));
        }
        es.resize(es.len() + n_extra, 0x5A);
        let mut pes = vec![0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5, 0x21, 0, 1, 0, 1];
        pes.extend(es);
        let mut v = Vec::new();
        let mut first = true;
        let mut rest = &pes[..];
        let mut cc = cc0;
        while !rest.is_empty() {
            let mut p = vec![0x47, if first { 0x41 } else { 0x01 }, 0x00, 0x10 | (cc & 0xF)];
            if first && with_rai {
                p[3] |= 0x20;
                p.extend_from_slice(&[1, 0x40]);
            }
            let room = PKT - p.len();
            if rest.len() < room {
                // stuff with an adaptation field
                let pad = room - rest.len();
                if p[3] & 0x20 == 0 {
                    p[3] |= 0x20;
                    p.push((pad - 1) as u8);
                    if pad > 1 {
                        p.push(0);
                        p.resize(p.len() + pad - 2, 0xFF);
                    }
                } else {
                    p[4] += pad as u8;
                    let at = 6;
                    for _ in 0..pad {
                        p.insert(at, 0xFF);
                    }
                }
            }
            let n = rest.len().min(PKT - p.len());
            p.extend_from_slice(&rest[..n]);
            rest = &rest[n..];
            assert_eq!(p.len(), PKT);
            v.push(p);
            first = false;
            cc = cc.wrapping_add(1);
        }
        v
    }

    fn audio(start: bool, cc: u8) -> Vec<u8> {
        let mut p = vec![0x47, if start { 0x41 } else { 0x01 }, 0x01, 0x10 | (cc & 0xF)];
        if start {
            p.extend_from_slice(&[0, 0, 1, 0xBD, 0, 100]);
        }
        p.resize(PKT, 0xAA);
        p
    }

    #[test]
    fn whole_mode_starts_at_idr() {
        let mut g = VideoGate::new(true);
        let p1 = au(false, false, 300, 0); // a P frame before the IDR
        let i1 = au(true, true, 400, 3);
        let mut input = vec![audio(false, 9), board_pat(), pmt_with_video(0), audio(true, 0)];
        input.extend(p1.iter().cloned());
        input.push(audio(false, 1));
        input.push(i1[0].clone());
        input.push(audio(false, 2)); // continuation of an audio PES started before the IDR
        input.extend(i1[1..].iter().cloned());
        input.push(audio(true, 3));
        let mut out = Vec::new();
        for d in input.chunks(3) {
            out.extend(g.push(&d.concat()));
            if !out.is_empty() {
                assert!(g.info.is_some());
            }
        }
        let info = g.info.clone().unwrap();
        assert_eq!((info.width, info.height, info.full_range), (640, 360, Some(true)));
        let mut want = vec![board_pat(), pmt_with_video(0)];
        want.extend(i1.iter().cloned());
        want.push(audio(true, 3));
        assert_eq!(out, want.concat());
        assert!(!g.waiting_for_idr());
        assert_eq!(g.skipped_frames, 1);
        // afterwards everything passes
        let p2 = au(false, false, 10, 6);
        assert_eq!(g.push(&[p2.concat(), audio(false, 4)].concat()), [p2.concat(), audio(false, 4)].concat());
    }

    #[test]
    fn idr_without_rai_is_found_by_its_nal_units() {
        let mut g = VideoGate::new(true);
        let i1 = au(true, false, 50, 0);
        let out = g.push(&[board_pat(), pmt_with_video(0), i1.concat()].concat());
        assert_eq!(out, [board_pat(), pmt_with_video(0), i1.concat()].concat());
    }

    #[test]
    fn later_segment_keeps_audio_drops_video_until_idr() {
        let mut g = VideoGate::new(false);
        let p1 = au(false, false, 300, 0);
        let i1 = au(true, true, 10, 3);
        let mut input = vec![board_pat(), pmt_with_video(0), audio(false, 0)];
        input.extend(p1.iter().cloned());
        input.push(audio(true, 1));
        input.extend(i1.iter().cloned());
        let out = g.push(&input.concat());
        let mut want = vec![board_pat(), pmt_with_video(0), audio(false, 0), audio(true, 1)];
        want.extend(i1.iter().cloned());
        assert_eq!(out, want.concat());
        assert_eq!(g.dropped, p1.len() as u64);
    }

    #[test]
    fn idr_start_and_pts() {
        let i1 = au(true, true, 10, 0);
        let p1 = au(false, false, 10, 0);
        assert!(is_idr_start(&i1[0]) && !is_idr_start(&p1[0]));
        assert!(is_idr_start(&au(true, false, 10, 0)[0]));
        // au() writes PTS bytes 21 00 01 00 01: PTS 0
        assert_eq!(pes_pts(&p1[0]), Some(0));
        let mut q = au(false, false, 300, 0)[0].clone(); // no adaptation field
        // PTS = 0x1_2345_6789 (33 bits) at payload offset 9
        let pts: u64 = 0x1_2345_6789;
        let k = 4 + 9;
        q[k] = 0x21 | (((pts >> 30) as u8 & 7) << 1);
        q[k + 1] = (pts >> 22) as u8;
        q[k + 2] = (((pts >> 15) as u8) << 1) | 1;
        q[k + 3] = (pts >> 7) as u8;
        q[k + 4] = ((pts as u8) << 1) | 1;
        assert_eq!(pes_pts(&q), Some(pts));
    }

    #[test]
    fn audio_only_passes_everything() {
        let mut g = VideoGate::new(true);
        let a = audio(true, 0);
        assert!(g.push(&[a.clone(), board_pat()].concat()).is_empty()); // held until the PMT
        let out = g.push(&[make_pmt(0, 48000, 0), audio(false, 1)].concat());
        assert_eq!(out, [a, board_pat(), make_pmt(0, 48000, 0), audio(false, 1)].concat());
        assert!(!g.has_video() && !g.waiting_for_idr() && g.info.is_none());
    }
}
