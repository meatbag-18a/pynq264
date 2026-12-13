//! Just enough H.264 (ITU-T H.264) to tag a recording: Annex B NAL splitting and the SPS
//! fields up to the VUI's video_signal_type (size, profile, level, range, colour
//! description). The board's SPS is Baseline with full range and BT.709 by default.

pub const NAL_IDR: u8 = 5;
pub const NAL_SPS: u8 = 7;

/// NAL units (without start codes, emulation prevention still in) of an Annex B buffer.
/// The last one is returned only if `complete_tail` (no later start code may extend it).
pub fn nal_units(es: &[u8], complete_tail: bool) -> Vec<&[u8]> {
    let mut starts = Vec::new(); // index of the first byte after each start code
    let mut i = 0;
    while i + 3 <= es.len() {
        if es[i] == 0 && es[i + 1] == 0 && es[i + 2] == 1 {
            starts.push(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut v = Vec::new();
    for (k, &s) in starts.iter().enumerate() {
        let end = match starts.get(k + 1) {
            Some(&n) => {
                // the next start code is 00 00 01 at n-3; a 4-byte one has one more zero
                let mut e = n - 3;
                while e > s && es[e - 1] == 0 {
                    e -= 1;
                }
                e
            }
            None if complete_tail => es.len(),
            None => break,
        };
        if end > s {
            v.push(&es[s..end]);
        }
    }
    v
}

pub fn nal_type(nal: &[u8]) -> u8 {
    nal.first().map(|b| b & 0x1F).unwrap_or(0)
}

/// RBSP: the NAL payload without emulation_prevention_three_bytes (00 00 03 -> 00 00).
fn rbsp(nal: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(nal.len());
    let mut zeros = 0;
    for &b in nal {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        zeros = if b == 0 { zeros + 1 } else { 0 };
        out.push(b);
    }
    out
}

struct Bits<'a> {
    d: &'a [u8],
    pos: usize,
}

impl<'a> Bits<'a> {
    fn u(&mut self, n: u32) -> Option<u32> {
        let mut v = 0u32;
        for _ in 0..n {
            let byte = *self.d.get(self.pos / 8)?;
            v = (v << 1) | ((byte >> (7 - self.pos % 8)) & 1) as u32;
            self.pos += 1;
        }
        Some(v)
    }
    fn flag(&mut self) -> Option<bool> {
        self.u(1).map(|b| b == 1)
    }
    fn ue(&mut self) -> Option<u32> {
        let mut lz = 0;
        while self.u(1)? == 0 {
            lz += 1;
            if lz > 31 {
                return None;
            }
        }
        Some(((1u64 << lz) - 1 + self.u(lz)? as u64) as u32)
    }
    fn se(&mut self) -> Option<i32> {
        let k = self.ue()? as i64;
        Some(if k & 1 == 1 { ((k + 1) / 2) as i32 } else { (-(k / 2)) as i32 })
    }
}

fn skip_scaling_list(b: &mut Bits, n: usize) -> Option<()> {
    let (mut last, mut next) = (8i32, 8i32);
    for _ in 0..n {
        if next != 0 {
            next = (last + b.se()? + 256) % 256;
        }
        if next != 0 {
            last = next;
        }
    }
    Some(())
}

/// What a recording needs to know about the video, from the SPS.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VideoInfo {
    pub profile_idc: u8,
    pub level_idc: u8,
    pub width: u32,
    pub height: u32,
    /// VUI video_full_range_flag, if video_signal_type_present_flag
    pub full_range: Option<bool>,
    /// VUI colour_primaries, transfer_characteristics, matrix_coefficients, if present
    pub colour: Option<(u8, u8, u8)>,
    /// VUI chroma_sample_loc_type_top_field, if chroma_loc_info_present_flag (the board
    /// signals 1: chroma at the centre of each 2 x 2 block)
    pub chroma_loc: Option<u8>,
}

/// Parse an SPS NAL unit (with its header byte).
pub fn parse_sps(nal: &[u8]) -> Option<VideoInfo> {
    if nal_type(nal) != NAL_SPS {
        return None;
    }
    let r = rbsp(&nal[1..]);
    let mut b = Bits { d: &r, pos: 0 };
    let profile_idc = b.u(8)? as u8;
    b.u(8)?; // constraint flags
    let level_idc = b.u(8)? as u8;
    b.ue()?; // seq_parameter_set_id
    let mut chroma_format_idc = 1;
    let mut separate_colour_plane = false;
    if matches!(profile_idc, 100 | 110 | 122 | 244 | 44 | 83 | 86 | 118 | 128 | 138 | 139 | 134 | 135) {
        chroma_format_idc = b.ue()?;
        if chroma_format_idc == 3 {
            separate_colour_plane = b.flag()?;
        }
        b.ue()?; // bit_depth_luma_minus8
        b.ue()?; // bit_depth_chroma_minus8
        b.flag()?; // qpprime_y_zero_transform_bypass_flag
        if b.flag()? {
            for i in 0..if chroma_format_idc == 3 { 12 } else { 8 } {
                if b.flag()? {
                    skip_scaling_list(&mut b, if i < 6 { 16 } else { 64 })?;
                }
            }
        }
    }
    b.ue()?; // log2_max_frame_num_minus4
    match b.ue()? {
        0 => {
            b.ue()?; // log2_max_pic_order_cnt_lsb_minus4
        }
        1 => {
            b.flag()?;
            b.se()?;
            b.se()?;
            for _ in 0..b.ue()? {
                b.se()?;
            }
        }
        _ => {}
    }
    b.ue()?; // max_num_ref_frames
    b.flag()?; // gaps_in_frame_num_value_allowed_flag
    let w_mbs = b.ue()? + 1;
    let h_map = b.ue()? + 1;
    let frame_mbs_only = b.flag()?;
    if !frame_mbs_only {
        b.flag()?; // mb_adaptive_frame_field_flag
    }
    b.flag()?; // direct_8x8_inference_flag
    let mut width = w_mbs * 16;
    let mut height = h_map * 16 * if frame_mbs_only { 1 } else { 2 };
    if b.flag()? {
        let (l, rr, t, bt) = (b.ue()?, b.ue()?, b.ue()?, b.ue()?);
        let chroma_array_type = if separate_colour_plane { 0 } else { chroma_format_idc };
        let (cx, cy) = match chroma_array_type {
            1 => (2, 2),
            2 => (2, 1),
            _ => (1, 1),
        };
        let cy = cy * if frame_mbs_only { 1 } else { 2 };
        width = width.checked_sub(cx * (l + rr))?;
        height = height.checked_sub(cy * (t + bt))?;
    }
    let mut info = VideoInfo { profile_idc, level_idc, width, height, full_range: None, colour: None,
                                 chroma_loc: None };
    if b.flag()? {
        // vui_parameters()
        if b.flag()? {
            if b.u(8)? == 255 {
                b.u(32)?; // sar_width, sar_height
            }
        }
        if b.flag()? {
            b.flag()?; // overscan_appropriate_flag
        }
        if b.flag()? {
            b.u(3)?; // video_format
            info.full_range = Some(b.flag()?);
            if b.flag()? {
                info.colour = Some((b.u(8)? as u8, b.u(8)? as u8, b.u(8)? as u8));
            }
        }
        if b.flag() == Some(true) {
            // chroma_loc_info_present_flag: top field, bottom field (frames: the same);
            // a short VUI here only loses the siting, not the rest
            info.chroma_loc = b.ue().map(|t| t.min(255) as u8);
        }
    }
    Some(info)
}

impl VideoInfo {
    /// Full range unless the VUI says limited (the board's default is full).
    pub fn is_full_range(&self) -> bool {
        self.full_range.unwrap_or(true)
    }

    /// ffmpeg's -color_primaries, -color_trc, -colorspace values: the VUI's where given
    /// (not 2 = unspecified), else BT.709.
    pub fn ffmpeg_colour(&self) -> (String, String, String) {
        let (p, t, m) = self.colour.unwrap_or((1, 1, 1));
        let pick = |v: u8, names: &[(u8, &str)]| -> String {
            if v == 2 {
                return "bt709".into();
            }
            names.iter().find(|n| n.0 == v).map(|n| n.1.to_string()).unwrap_or_else(|| v.to_string())
        };
        (
            pick(p, &[(1, "bt709"), (4, "bt470m"), (5, "bt470bg"), (6, "smpte170m"), (7, "smpte240m"),
                      (8, "film"), (9, "bt2020"), (12, "smpte432")]),
            pick(t, &[(1, "bt709"), (4, "gamma22"), (5, "gamma28"), (6, "smpte170m"), (7, "smpte240m"),
                      (8, "linear"), (13, "iec61966-2-1"), (14, "bt2020-10"), (15, "bt2020-12"),
                      (16, "smpte2084"), (18, "arib-std-b67")]),
            pick(m, &[(0, "gbr"), (1, "bt709"), (4, "fcc"), (5, "bt470bg"), (6, "smpte170m"),
                      (7, "smpte240m"), (8, "ycgco"), (9, "bt2020nc"), (10, "bt2020c")]),
        )
    }

    /// ffmpeg's -chroma_sample_location name of the VUI's chroma_sample_loc_type, if given
    /// (type T is AVChromaLocation T + 1).
    pub fn ffmpeg_chroma_loc(&self) -> Option<&'static str> {
        const NAMES: [&str; 6] = ["left", "center", "topleft", "top", "bottomleft", "bottom"];
        self.chroma_loc.and_then(|t| NAMES.get(t as usize).copied())
    }

    /// ffmpeg options that tag the output with this stream's colour (range from the VUI,
    /// full by default; BT.709 by default) and, if the VUI gives it, the chroma siting
    /// (so an x265 re-encode signals it too).
    pub fn ffmpeg_colour_args(&self) -> Vec<String> {
        let (p, t, m) = self.ffmpeg_colour();
        let mut a: Vec<String> = vec![
            "-color_range".into(), if self.is_full_range() { "pc" } else { "tv" }.into(),
            "-color_primaries".into(), p, "-color_trc".into(), t, "-colorspace".into(), m,
        ];
        if let Some(c) = self.ffmpeg_chroma_loc() {
            a.extend(["-chroma_sample_location".into(), c.into()]);
        }
        a
    }

    pub fn describe(&self) -> String {
        let prof = match self.profile_idc {
            66 => "Baseline".to_string(),
            77 => "Main".to_string(),
            100 => "High".to_string(),
            p => format!("profile {}", p),
        };
        let (p, t, m) = self.ffmpeg_colour();
        format!("H.264 {}x{} {} level {}.{}, {} range{}, primaries {} transfer {} matrix {}{}",
                self.width, self.height, prof, self.level_idc / 10, self.level_idc % 10,
                if self.is_full_range() { "full" } else { "limited" },
                if self.full_range.is_none() { " (not in the VUI: assumed)" } else { "" },
                p, t, m, if self.colour.is_none() { " (not in the VUI: assumed)" } else { "" })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    // SPSs written by x264 (ffmpeg 7.1, -profile:v baseline): 640x360 full range BT.709;
    // 1920x1080 limited BT.709 (cropped from 1088); 640x360 without video_signal_type.
    const SPS_FULL: &str = "6742c01eda0280bfe5c05b808080a0000003002000000781e2c5d4";
    const SPS_LIMITED_1080: &str = "6742c028da01e0089f97016a02020280000003008000001e078c1950";
    const SPS_NO_SIGNAL_TYPE: &str = "6742c01eda0280bfe5c044000003000400000300f03c58ba80";

    #[test]
    fn x264_sps() {
        let i = parse_sps(&hex(SPS_FULL)).unwrap();
        assert_eq!((i.profile_idc, i.level_idc, i.width, i.height), (66, 30, 640, 360));
        assert_eq!(i.full_range, Some(true));
        assert_eq!(i.colour, Some((1, 1, 1)));
        assert_eq!(i.ffmpeg_colour_args().join(" "),
                   "-color_range pc -color_primaries bt709 -color_trc bt709 -colorspace bt709");

        let i = parse_sps(&hex(SPS_LIMITED_1080)).unwrap();
        assert_eq!((i.width, i.height, i.level_idc), (1920, 1080, 40));
        assert_eq!(i.full_range, Some(false));
        assert!(i.ffmpeg_colour_args().join(" ").starts_with("-color_range tv -color_primaries bt709"));

        let i = parse_sps(&hex(SPS_NO_SIGNAL_TYPE)).unwrap();
        assert_eq!((i.width, i.height), (640, 360));
        assert_eq!((i.full_range, i.colour), (None, None));
        assert!(i.is_full_range());
        assert_eq!(i.ffmpeg_colour_args()[1], "pc");
        assert!(i.describe().contains("full range (not in the VUI: assumed)"), "{}", i.describe());
    }

    // The board's SPS (sim/hardh264/h264hdr.py 1920 1080 --chroma-loc 1, as sw/pump/venc.c
    // writes it): full range, BT.709, chroma_sample_loc_type 1 (centre of the 2 x 2 block).
    const SPS_BOARD: &str = "6742c033da01e0089f966e0202034810";

    #[test]
    fn board_sps_chroma_loc() {
        let i = parse_sps(&hex(SPS_BOARD)).unwrap();
        assert_eq!((i.profile_idc, i.level_idc, i.width, i.height), (66, 51, 1920, 1080));
        assert_eq!((i.full_range, i.colour, i.chroma_loc), (Some(true), Some((1, 1, 1)), Some(1)));
        assert_eq!(i.ffmpeg_colour_args().join(" "),
                   "-color_range pc -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
                    -chroma_sample_location center");
        assert_eq!(parse_sps(&hex(SPS_FULL)).unwrap().chroma_loc, None);
    }

    #[test]
    fn garbage_and_unspecified() {
        assert!(parse_sps(&hex("6742")).is_none());
        assert!(parse_sps(&hex("68ce3880")).is_none()); // a PPS
        let mut i = parse_sps(&hex(SPS_FULL)).unwrap();
        i.colour = Some((2, 2, 2));
        assert_eq!(i.ffmpeg_colour().0, "bt709");
        i.colour = Some((9, 16, 9));
        assert_eq!(i.ffmpeg_colour(), ("bt2020".into(), "smpte2084".into(), "bt2020nc".into()));
        i.colour = Some((200, 1, 1));
        assert_eq!(i.ffmpeg_colour().0, "200");
    }

    #[test]
    fn annex_b_split() {
        let es = hex("0000000109f0000000016742c01e00000168ce38800000016588aa00000300");
        let n = nal_units(&es, false);
        assert_eq!(n.iter().map(|x| nal_type(x)).collect::<Vec<_>>(), vec![9, 7, 8]);
        assert_eq!(n[1], &hex("6742c01e")[..]);
        let n = nal_units(&es, true);
        assert_eq!(n.len(), 4);
        assert_eq!(nal_type(n[3]), NAL_IDR);
        assert_eq!(rbsp(&hex("0000030100000300")), hex("000001000000"));
    }
}
