//! The board's control protocol (docs/protocol.md, "Control port"): request formatting and
//! reply parsing. No I/O here.

/// Largest request the board accepts (bytes).
pub const MAX_REQUEST: usize = 256;
/// Ranges per `nack` request (protocol limit).
pub const MAX_NACK_RANGES: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Format {
    Ts,
    Rtx,
    Test,
}

impl Format {
    pub fn parse(s: &str) -> Option<Format> {
        match s {
            "ts" => Some(Format::Ts),
            "rtx" => Some(Format::Rtx),
            "test" => Some(Format::Test),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Format::Ts => "ts",
            Format::Rtx => "rtx",
            Format::Test => "test",
        }
    }
}

/// `start [port] [format]`
pub fn start_cmd(port: Option<u16>, format: Option<Format>) -> String {
    let mut s = String::from("start");
    if let Some(p) = port {
        s.push_str(&format!(" {}", p));
    }
    if let Some(f) = format {
        s.push(' ');
        s.push_str(f.name());
    }
    s
}

/// `set key=value ...`; checks the shape only (the board validates keys and values).
pub fn set_cmd<S: AsRef<str>>(pairs: &[S]) -> Result<String, String> {
    if pairs.is_empty() {
        return Err("set: no key=value pairs".into());
    }
    let mut s = String::from("set");
    for p in pairs {
        let p = p.as_ref();
        let ok = match p.split_once('=') {
            Some((k, v)) => !k.is_empty() && !v.is_empty(),
            None => false,
        };
        if !ok || !p.bytes().all(|b| b.is_ascii_graphic()) {
            return Err(format!("set: '{}' is not key=value", p));
        }
        s.push(' ');
        s.push_str(p);
    }
    if s.len() > MAX_REQUEST {
        return Err(format!("set: request longer than {} bytes", MAX_REQUEST));
    }
    Ok(s)
}

/// Sequence numbers (in stream order, wrapping at 2^32) -> ranges (first, count).
pub fn seq_ranges(seqs: &[u32]) -> Vec<(u32, u32)> {
    let mut r: Vec<(u32, u32)> = Vec::new();
    for &s in seqs {
        if let Some(last) = r.last_mut() {
            if last.0.wrapping_add(last.1) == s {
                last.1 += 1;
                continue;
            }
        }
        r.push((s, 1));
    }
    r
}

/// Ranges -> `nack f1 c1 f2 c2 ...` requests, each with at most 16 ranges and 256 bytes.
/// A range that wraps past 2^32 is split (the board's ranges don't wrap).
pub fn nack_cmds(ranges: &[(u32, u32)]) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut n = 0;
    let mut split = Vec::with_capacity(ranges.len());
    for &(f, c) in ranges {
        if c == 0 {
            continue;
        }
        let room = (u32::MAX - f) as u64 + 1;
        if c as u64 > room {
            split.push((f, room as u32));
            split.push((0, c - room as u32));
        } else {
            split.push((f, c));
        }
    }
    for (f, c) in split {
        let item = if c == 1 { format!(" {} 1", f) } else { format!(" {} {}", f, c) };
        if n == MAX_NACK_RANGES || (n > 0 && cur.len() + item.len() > MAX_REQUEST) {
            out.push(std::mem::take(&mut cur));
            n = 0;
        }
        if n == 0 {
            cur.push_str("nack");
        }
        cur.push_str(&item);
        n += 1;
    }
    if n > 0 {
        out.push(cur);
    }
    out
}

/// A reply datagram: `ok <verb> ...` or `err <reason> ...`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reply {
    pub ok: bool,
    pub text: String,
    pub words: Vec<String>,
}

impl Reply {
    pub fn parse(data: &[u8]) -> Reply {
        let text = String::from_utf8_lossy(data).trim_end_matches(['\r', '\n', ' ', '\0']).to_string();
        let words: Vec<String> = text.split_ascii_whitespace().map(|w| w.to_string()).collect();
        let ok = words.first().map(|w| w == "ok").unwrap_or(false);
        Reply { ok, text, words }
    }
    /// The word after ok/err: the command (`status`, `start`, ...) or the error reason.
    pub fn verb(&self) -> &str {
        self.words.get(1).map(|s| s.as_str()).unwrap_or("")
    }
    /// key=value words, in order.
    pub fn pairs(&self) -> Vec<(&str, &str)> {
        self.words.iter().filter_map(|w| w.split_once('=')).collect()
    }
    /// The first value of `key` (status replies list settings after the counters; keys are
    /// unique in practice).
    pub fn get(&self, key: &str) -> Option<&str> {
        self.pairs().into_iter().find(|(k, _)| *k == key).map(|(_, v)| v)
    }
    pub fn get_u64(&self, key: &str) -> Option<u64> {
        self.get(key).and_then(|v| v.parse().ok())
    }
    /// Is this the reply to request `req`? Error replies can't be matched and are accepted.
    pub fn answers(&self, req: &str) -> bool {
        if !self.ok {
            return true;
        }
        let cmd = req.split_ascii_whitespace().next().unwrap_or("");
        self.verb() == cmd
    }
    /// `ok start <ip>:<port> <format>` -> (destination, format)
    pub fn start_info(&self) -> Option<(String, String)> {
        if !self.ok || self.verb() != "start" {
            return None;
        }
        Some((self.words.get(2)?.clone(), self.words.get(3)?.clone()))
    }
    /// `ok nack queued=N expired=M` -> (N, M)
    pub fn nack_info(&self) -> Option<(u64, u64)> {
        if !self.ok || self.verb() != "nack" {
            return None;
        }
        Some((self.get_u64("queued")?, self.get_u64("expired")?))
    }

    /// JSON object: {"ok": bool, "reply": "...", "verb": "...", "values": {key: value}}
    /// (integers as numbers, everything else as strings; words that aren't key=value are
    /// listed in "args").
    pub fn to_json(&self) -> String {
        let mut s = String::from("{");
        s.push_str(&format!("\"ok\":{},\"verb\":{},\"reply\":{}", self.ok, json_str(self.verb()),
                            json_str(&self.text)));
        let args: Vec<&String> = self.words.iter().skip(2).filter(|w| !w.contains('=')).collect();
        s.push_str(",\"args\":[");
        for (i, a) in args.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&json_str(a));
        }
        s.push_str("],\"values\":{");
        let mut seen = std::collections::HashSet::new();
        let mut first = true;
        for (k, v) in self.pairs() {
            if !seen.insert(k) {
                continue;
            }
            if !first {
                s.push(',');
            }
            first = false;
            s.push_str(&json_str(k));
            s.push(':');
            if is_json_int(v) {
                s.push_str(v);
            } else {
                s.push_str(&json_str(v));
            }
        }
        s.push_str("}}");
        s
    }
}

fn is_json_int(v: &str) -> bool {
    let d = v.strip_prefix('-').unwrap_or(v);
    !d.is_empty() && d.len() <= 18 && d.bytes().all(|b| b.is_ascii_digit())
        && (d == "0" || !d.starts_with('0'))
}

pub fn json_str(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_forms() {
        // docs/protocol.md: `start`, `start 6000`, `start rtx`, `start 6000 rtx`
        assert_eq!(start_cmd(None, None), "start");
        assert_eq!(start_cmd(Some(6000), None), "start 6000");
        assert_eq!(start_cmd(None, Some(Format::Rtx)), "start rtx");
        assert_eq!(start_cmd(Some(6000), Some(Format::Rtx)), "start 6000 rtx");
        assert_eq!(Format::parse("ts"), Some(Format::Ts));
        assert_eq!(Format::parse("x"), None);
    }

    #[test]
    fn set_forms() {
        assert_eq!(set_cmd(&["ts_rate=4000000", "synth_fs=48000"]).unwrap(),
                   "set ts_rate=4000000 synth_fs=48000");
        assert!(set_cmd::<&str>(&[]).is_err());
        assert!(set_cmd(&["ts_rate"]).is_err());
        assert!(set_cmd(&["=1"]).is_err());
        assert!(set_cmd(&["a=b c"]).is_err());
        let long: Vec<String> = (0..40).map(|i| format!("key{}=value{}", i, i)).collect();
        assert!(set_cmd(&long).is_err());
    }

    #[test]
    fn nack_example() {
        // protocol.md wire example: a loss of datagram 1041 -> `nack 1041 1`
        assert_eq!(nack_cmds(&seq_ranges(&[1041])), vec!["nack 1041 1"]);
        assert_eq!(nack_cmds(&seq_ranges(&[5, 6, 7, 9, 20, 21])), vec!["nack 5 3 9 1 20 2"]);
    }

    #[test]
    fn nack_limits() {
        // 16 ranges per request
        let seqs: Vec<u32> = (0..40).map(|i| i * 2).collect();
        let cmds = nack_cmds(&seq_ranges(&seqs));
        assert_eq!(cmds.len(), 3);
        assert_eq!(cmds[0].split(' ').count(), 1 + 32);
        assert_eq!(cmds[2].split(' ').count(), 1 + 16);
        // 256 bytes with large sequence numbers
        let ranges: Vec<(u32, u32)> = (0..16).map(|i| (4_000_000_000 + i * 10_000, 1000)).collect();
        let cmds = nack_cmds(&ranges);
        assert!(cmds.len() == 2 && cmds.iter().all(|c| c.len() <= MAX_REQUEST));
        let total: usize = cmds.iter().map(|c| c.split(' ').count() - 1).sum();
        assert_eq!(total, 32);
        // ranges joined across the 2^32 wrap, then split for the board
        let r = seq_ranges(&[u32::MAX - 1, u32::MAX, 0, 1]);
        assert_eq!(r, vec![(u32::MAX - 1, 4)]);
        assert_eq!(nack_cmds(&r), vec![format!("nack {} 2 0 2", u32::MAX - 1)]);
        assert!(nack_cmds(&[(3, 0)]).is_empty());
    }

    #[test]
    fn replies() {
        let r = Reply::parse(b"ok set port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=100 synth_fs=48000\n");
        assert!(r.ok && r.verb() == "set");
        assert_eq!(r.get("ts_rate"), Some("4000000"));
        assert_eq!(r.get_u64("synth_fs"), Some(48000));
        assert!(r.answers("set ts_rate=4000000"));
        assert!(!r.answers("status"));

        let r = Reply::parse(b"ok start 192.168.2.100:5004 rtx");
        assert_eq!(r.start_info(), Some(("192.168.2.100:5004".into(), "rtx".into())));
        let r = Reply::parse(b"ok nack queued=1 expired=0");
        assert_eq!(r.nack_info(), Some((1, 0)));
        assert!(!r.answers("keepalive"));
        let r = Reply::parse(b"ok keepalive");
        assert!(r.answers("keepalive") && !r.answers("status"));
        let r = Reply::parse(b"err not-owner");
        assert!(!r.ok && r.verb() == "not-owner" && r.answers("keepalive"));
        let r = Reply::parse(b"ok stop idle");
        assert!(r.ok && r.answers("stop"));
        let r = Reply::parse(b"err bad-value ts_rate");
        assert_eq!(r.words, vec!["err", "bad-value", "ts_rate"]);
    }

    #[test]
    fn status_json() {
        let r = Reply::parse(b"ok status build=v1-2-g0 ip=192.168.2.254 link=up speed=1000 streaming=0 aud_hz=44100 aud_lead_ms=-3 x=007 q=\"a\"");
        assert_eq!(r.get_u64("aud_hz"), Some(44100));
        let j = r.to_json();
        assert!(j.starts_with("{\"ok\":true,\"verb\":\"status\""), "{}", j);
        assert!(j.contains("\"aud_hz\":44100"));
        assert!(j.contains("\"aud_lead_ms\":-3"));
        assert!(j.contains("\"x\":\"007\""));
        assert!(j.contains("\"build\":\"v1-2-g0\""));
        assert!(j.contains("\"q\":\"\\\"a\\\"\""));
        assert!(j.ends_with("}}"));
    }
}
