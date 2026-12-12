//! Command-line parsing (std only). Options before the command are global; after it they
//! belong to the command, where `--port` means the stream port (as in `start --port 6000`).

use std::collections::HashMap;

pub const USAGE: &str = "\
mirrorctl: control the fpga-video-mirror board and record its stream (docs/protocol.md)

usage: mirrorctl [global options] <command> [command options]

commands:
  status [--json]                 print the board's status reply
  set key=value ...               settings for the next start (port, format, source, ts_rate,
                                  rtx_mbps, delay_ms, synth_fs)
  start [--format ts|rtx] [--port N] [--seconds S]
                                  start streaming to this PC, keep it alive (keepalive every
                                  1 s) until Ctrl-C (or S seconds), then stop; receive it with
                                  another program meanwhile (ffplay/vlc udp://@:5004 for ts)
  stop                            stop the stream
  send 'TEXT'                     send any control request, print the reply
  record OUT.mkv [options]        start, receive, record to MKV via ffmpeg, stop. Audio: FLAC.
                                  Video: starts at the first IDR, tagged with the stream's
                                  colour (range from its VUI, full by default; BT.709)
      --video copy|x265           copy: the board's H.264 bit for bit (default); x265: encode
      --crf N | --bitrate R       x265 quality (default --crf 18) or bitrate (20M, 8000k)
      --preset P                  x265 preset (default medium)
      --x265-params S             passed to x265 (e.g. tune=grain)
      --later                     with --video x265: record a copy now (OUT.src.mkv) and write
                                  OUT.transcode.sh (.cmd) that runs `mirrorctl transcode`
      --switch-backlog-mb N       x265 without --later: when x265 falls N MB behind (default
                                  64), switch to copy at the next IDR (OUT.part1.mkv x265,
                                  OUT.part2.src.mkv copy) and write OUT.join.sh (.cmd)
      --view                      also show the stream live (as `view`)
      --max-backlog-mb N          stop if ffmpeg (copy too) falls N MB behind (default 2048)
      --format rtx|ts             stream format (default rtx: retransmission of lost datagrams)
      --seconds S                 record S seconds (default: until Ctrl-C)
      --ts FILE.ts                also save the raw MPEG-TS as received
      --port N                    stream port (default 5004, or --stream-port)
      --set key=value             send `set` before starting (repeatable)
      --audio-rate HZ             label the audio with this rate (default: the PMT's PMAI
                                  descriptor, else the board's status)
      --force                     overwrite existing output files
      --ffmpeg PATH               ffmpeg binary (default: ffmpeg on PATH)
      --ffmpeg-loglevel L         ffmpeg's -loglevel (default warning)
      --wait S                    give up if no stream arrives within S s (default 5)
      --idle S                    end when no data arrives for S s (default 3)
      --retry-ms MS               rtx: re-NACK interval (default 40)
      --give-up-ms MS             rtx: give up on a datagram after MS (default 1500)
      --rcvbuf BYTES              socket receive buffer to ask for (default 33554432)
      --drop P                    drop this fraction of datagrams on arrival (rtx test)
      --quiet                     no progress lines
  view [options]                  start, show the stream live in mpv or ffplay (the first on
                                  PATH), stop when the player is closed or on Ctrl-C
      --player PATH               the player (mpv-style if its name contains mpv, else ffplay)
      --format, --port, --seconds, --set, --audio-rate, --wait, --idle   as for record
  transcode IN.mkv OUT.mkv [--crf N | --bitrate R] [--preset P] [--x265-params S] [--force]
                                  re-encode a copy recording's video with x265 (audio copied),
                                  keeping its colour tags; no board needed
  join A.mkv B.mkv OUT.mkv --gap-90k N [--force]
                                  B after A in one file (copy), B's first frame N/90000 s
                                  after A's; written into OUT.join.sh by record

global options:
  --board IP          board address (default 192.168.1.254)
  --port N            board control port (default 5000); also --ctrl-port
  --stream-port N     local stream port (default 5004)
  --bind IP           local address to use (default: any; give this PC's 192.168.1.x
                      address if it has several interfaces)
  --timeout MS        reply timeout per try (default 1000)
  --retries N         tries per request (default 3)
  -h, --help          this text;  --version

exit status: 0 ok, 1 error, 2 usage, 3 recorded but the stream had losses (rtx datagrams
not recovered, or continuity-counter errors)
";

/// Options that take a value.
const VALUED: &[&str] = &[
    "--board", "--port", "--ctrl-port", "--stream-port", "--bind", "--timeout", "--retries",
    "--format", "--seconds", "--ts", "--set", "--audio-rate", "--ffmpeg", "--ffmpeg-loglevel",
    "--wait", "--idle", "--retry-ms", "--give-up-ms", "--rcvbuf", "--drop", "--video", "--crf",
    "--bitrate", "--preset", "--x265-params", "--player", "--max-backlog-mb", "--switch-backlog-mb",
    "--test-switch-after-frames", "--gap-90k",
];
/// Flags.
const FLAGS: &[&str] = &["--json", "--force", "--quiet", "--help", "-h", "--version", "--later", "--view",
                         "--test-split-anywhere"];

#[derive(Debug, Default)]
pub struct Args {
    pub command: Option<String>,
    pub positional: Vec<String>,
    /// global option values (before the command)
    pub global: HashMap<String, Vec<String>>,
    /// command option values (after the command)
    pub local: HashMap<String, Vec<String>>,
}

impl Args {
    /// last value of an option: command-local first, then global (`--port` is never shared)
    pub fn get(&self, name: &str) -> Option<&str> {
        let l = self.local.get(name).and_then(|v| v.last());
        let g = if name == "--port" { None } else { self.global.get(name).and_then(|v| v.last()) };
        l.or(g).map(|s| s.as_str())
    }
    pub fn all(&self, name: &str) -> Vec<String> {
        let mut v = self.global.get(name).cloned().unwrap_or_default();
        v.extend(self.local.get(name).cloned().unwrap_or_default());
        v
    }
    pub fn flag(&self, name: &str) -> bool {
        self.local.contains_key(name) || self.global.contains_key(name)
    }
    pub fn global_get(&self, name: &str) -> Option<&str> {
        self.global.get(name).and_then(|v| v.last()).map(|s| s.as_str())
    }
    pub fn num<T: std::str::FromStr>(&self, name: &str, default: T) -> Result<T, String> {
        match self.get(name) {
            None => Ok(default),
            Some(v) => v.parse().map_err(|_| format!("{}: bad value '{}'", name, v)),
        }
    }
}

pub fn parse<I: IntoIterator<Item = String>>(it: I) -> Result<Args, String> {
    let mut a = Args::default();
    let mut it = it.into_iter();
    let mut only_positional = false;
    while let Some(arg) = it.next() {
        let map = if a.command.is_some() { &mut a.local } else { &mut a.global };
        if !only_positional && arg == "--" {
            only_positional = true;
            continue;
        }
        if !only_positional && arg.starts_with('-') && arg.len() > 1 && arg.parse::<f64>().is_err() {
            let (name, inline) = match arg.split_once('=') {
                Some((n, v)) if n.starts_with("--") => (n.to_string(), Some(v.to_string())),
                _ => (arg.clone(), None),
            };
            if FLAGS.contains(&name.as_str()) {
                if inline.is_some() {
                    return Err(format!("{} takes no value", name));
                }
                map.entry(name).or_default();
            } else if VALUED.contains(&name.as_str()) {
                let v = match inline {
                    Some(v) => v,
                    None => it.next().ok_or_else(|| format!("{} needs a value", name))?,
                };
                map.entry(name).or_default().push(v);
            } else {
                return Err(format!("unknown option {}", name));
            }
            continue;
        }
        if a.command.is_none() {
            a.command = Some(arg);
        } else {
            a.positional.push(arg);
        }
    }
    Ok(a)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> Args {
        parse(s.split_whitespace().map(String::from)).unwrap()
    }

    #[test]
    fn port_is_position_dependent() {
        let a = p("--port 15000 --board 127.0.0.1 start --port 6000 --format rtx");
        assert_eq!(a.command.as_deref(), Some("start"));
        assert_eq!(a.global_get("--port"), Some("15000"));
        assert_eq!(a.get("--port"), Some("6000"));
        assert_eq!(a.get("--board"), Some("127.0.0.1"));
        assert_eq!(a.get("--format"), Some("rtx"));
        let a = p("--port 15000 start");
        assert_eq!(a.get("--port"), None);
    }

    #[test]
    fn values_flags_positionals() {
        let a = p("record out.mkv --seconds=10 --set ts_rate=4000000 --set synth_fs=44100 --force --board 10.0.0.1");
        assert_eq!(a.positional, vec!["out.mkv"]);
        assert_eq!(a.num("--seconds", 0.0).unwrap(), 10.0);
        assert_eq!(a.all("--set"), vec!["ts_rate=4000000", "synth_fs=44100"]);
        assert!(a.flag("--force") && !a.flag("--json"));
        assert_eq!(a.get("--board"), Some("10.0.0.1"));
        assert!(a.num::<u16>("--board", 0).is_err());
        let a = p("set ts_rate=4000000 synth_fs=48000");
        assert_eq!(a.positional, vec!["ts_rate=4000000", "synth_fs=48000"]);
        assert!(parse(["--bogus".to_string()]).is_err());
        assert!(parse(["status".to_string(), "--json=1".to_string()]).is_err());
        assert!(parse(["--board".to_string()]).is_err());
        let a = p("record r.mkv --video x265 --crf 16 --preset slow --x265-params tune=grain --later --view");
        assert_eq!(a.get("--video"), Some("x265"));
        assert_eq!(a.get("--x265-params"), Some("tune=grain"));
        assert!(a.flag("--later") && a.flag("--view"));
        let a = p("send -- --odd");
        assert_eq!(a.positional, vec!["--odd"]);
    }
}
