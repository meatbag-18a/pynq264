//! The child processes fed with the board's MPEG-TS on their stdin: ffmpeg (MKV with FLAC
//! audio, video copied or encoded with libx265) and the live-view player (mpv or ffplay).
//! A writer thread feeds each pipe, so a slow child never stalls the network receiver.

use crate::h264::VideoInfo;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;

/// SMPTE 302M is always decoded as 48 kHz by ffmpeg (docs/protocol.md).
pub const DECODED_HZ: u32 = 48_000;

/// What to do with the video.
#[derive(Clone, Debug, PartialEq)]
pub enum Video {
    /// the board's H.264, bit for bit
    Copy,
    /// re-encode with libx265
    X265(X265),
}

#[derive(Clone, Debug, PartialEq)]
pub struct X265 {
    /// --crf (default 18 when neither --crf nor --bitrate is given)
    pub crf: Option<String>,
    /// --bitrate, ffmpeg's -b:v syntax (20M, 8000k)
    pub bitrate: Option<String>,
    pub preset: String,
    pub params: Option<String>,
}

impl X265 {
    /// ffmpeg's video encoder options. `repeat-headers=1` (VPS/SPS/PPS in front of every
    /// keyframe) comes first, so the parts of a recording that switched to copy can be
    /// joined into one file after the copy part is transcoded (`mirrorctl join`); the user's
    /// --x265-params follow and can override it.
    pub fn args(&self) -> Vec<String> {
        let mut a: Vec<String> = vec!["-c:v".into(), "libx265".into(), "-preset".into(), self.preset.clone()];
        match (&self.bitrate, &self.crf) {
            (Some(b), _) => a.extend(["-b:v".into(), b.clone()]),
            (None, Some(c)) => a.extend(["-crf".into(), c.clone()]),
            (None, None) => a.extend(["-crf".into(), "18".into()]),
        }
        let params = match &self.params {
            Some(p) if !p.is_empty() => format!("repeat-headers=1:{}", p),
            _ => "repeat-headers=1".to_string(),
        };
        a.extend(["-x265-params".into(), params]);
        a
    }

    /// The same as `mirrorctl transcode` options (for the --later script).
    pub fn cli_args(&self) -> Vec<String> {
        let mut a = vec!["--preset".to_string(), self.preset.clone()];
        if let Some(b) = &self.bitrate {
            a.extend(["--bitrate".into(), b.clone()]);
        } else if let Some(c) = &self.crf {
            a.extend(["--crf".into(), c.clone()]);
        }
        if let Some(p) = &self.params {
            a.extend(["--x265-params".into(), p.clone()]);
        }
        a
    }
}

#[derive(Clone, Debug)]
pub struct Options {
    pub bin: String,
    pub loglevel: String,
    pub overwrite: bool,
    pub video: Video,
}

/// ffmpeg's arguments for one output file.
///
/// Audio: decode 302M (24-bit, labelled 48 kHz), relabel to the true rate without
/// resampling, encode FLAC (lossless, keeps the 24 bits). The relabel is
/// `asetrate=R,asetpts=PTS*R/48000`: asetrate changes the rate but also scales the
/// timestamps by 48000/R (ffmpeg 7.1: a 5.0 s 44.1 kHz recording got 5.436 s of timestamps,
/// i.e. 9 % gaps between FLAC frames); asetpts scales them back, so the board's PTS (true
/// time, gaps from lost datagrams included) are kept. tests/loopback.sh checks the MKV's
/// duration against its sample count.
///
/// Video (`video` = the SPS of the stream's first IDR, None for audio-only): copied as is
/// (the default; the MKV holds the board's H.264 bit for bit, timestamps from its PTS) or
/// encoded with libx265. Either way the output is tagged with the stream's colour: range
/// from the SPS's VUI (full unless it says limited), BT.709 unless it says otherwise; for
/// x265 the same values go into the HEVC VUI (ffmpeg's libx265 wrapper takes them from
/// these options), so a full-range source stays full range.
pub fn args(out: &Path, audio_hz: u32, video: Option<&VideoInfo>, o: &Options) -> Vec<String> {
    let mut a: Vec<String> = vec![
        "-hide_banner", "-nostdin", "-loglevel", &o.loglevel,
        "-f", "mpegts", "-i", "pipe:0",
        "-map", "0:v?", "-map", "0:a",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    match &o.video {
        Video::Copy => a.extend(["-c:v".into(), "copy".into()]),
        Video::X265(x) => a.extend(x.args()),
    }
    if let Some(v) = video {
        a.extend(v.ffmpeg_colour_args());
    }
    if audio_hz != DECODED_HZ {
        a.push("-af".into());
        a.push(format!("asetrate={0},asetpts=PTS*{0}/{1}", audio_hz, DECODED_HZ));
    }
    for s in ["-c:a", "flac", "-f", "matroska", if o.overwrite { "-y" } else { "-n" }] {
        a.push(s.into());
    }
    a.push(out.to_string_lossy().into_owned());
    a
}

/// A child process fed through its stdin by a writer thread.
pub struct Pipe {
    child: Child,
    tx: Option<Sender<Vec<u8>>>,
    writer: Option<JoinHandle<Result<u64, String>>>,
    backlog: Arc<AtomicUsize>,
    pub bytes_queued: u64,
}

impl Pipe {
    pub fn spawn(mut cmd: Command, what: &str) -> Result<Pipe, String> {
        cmd.stdin(Stdio::piped());
        crate::sys::own_process_group(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| format!("cannot run {}: {}", what, e))?;
        let mut stdin = child.stdin.take().expect("piped stdin");
        let (tx, rx) = channel::<Vec<u8>>();
        let backlog = Arc::new(AtomicUsize::new(0));
        let bl = backlog.clone();
        let writer = std::thread::spawn(move || {
            let mut n = 0u64;
            for chunk in rx {
                bl.fetch_sub(chunk.len(), Ordering::Relaxed);
                stdin.write_all(&chunk).map_err(|e| format!("writing to the pipe: {}", e))?;
                n += chunk.len() as u64;
            }
            stdin.flush().map_err(|e| format!("writing to the pipe: {}", e))?;
            Ok(n) // stdin dropped here: the child sees EOF
        });
        Ok(Pipe { child, tx: Some(tx), writer: Some(writer), backlog, bytes_queued: 0 })
    }

    /// Queue bytes. False if the writer has stopped (the child exited).
    pub fn write(&mut self, data: Vec<u8>) -> bool {
        let Some(tx) = &self.tx else { return false };
        let n = data.len();
        self.backlog.fetch_add(n, Ordering::Relaxed);
        if tx.send(data).is_err() {
            self.backlog.fetch_sub(n, Ordering::Relaxed);
            return false;
        }
        self.bytes_queued += n as u64;
        true
    }

    /// Bytes queued but not yet taken by the child (it falling behind real time).
    pub fn backlog(&self) -> usize {
        self.backlog.load(Ordering::Relaxed)
    }

    /// Has the child exited?
    pub fn exited(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(Some(_)))
    }

    /// Close the child's input and wait for it to finish.
    pub fn finish(mut self) -> Result<ExitStatus, String> {
        drop(self.tx.take());
        let w = self.writer.take().map(|h| h.join());
        let st = self.child.wait().map_err(|e| format!("waiting for the child: {}", e))?;
        match w {
            Some(Ok(Err(e))) if st.success() => Err(e),
            Some(Err(_)) => Err("writer thread panicked".into()),
            _ => Ok(st),
        }
    }

    /// Stop feeding and kill the child (player closed or no longer wanted).
    /// What was queued is handed over first (up to 1 s).
    pub fn kill(mut self) {
        drop(self.tx.take());
        if let Some(w) = self.writer.take() {
            let t = std::time::Instant::now();
            while !w.is_finished() && t.elapsed() < std::time::Duration::from_secs(1) {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The ffmpeg writing one output file.
pub struct Ffmpeg {
    pub path: PathBuf,
    pub audio_hz: u32,
    pub pipe: Pipe,
}

impl Ffmpeg {
    pub fn spawn(out: &Path, audio_hz: u32, video: Option<&VideoInfo>, o: &Options) -> Result<Ffmpeg, String> {
        let mut cmd = Command::new(&o.bin);
        cmd.args(args(out, audio_hz, video, o)).stdout(Stdio::null()).stderr(Stdio::inherit());
        let pipe = Pipe::spawn(cmd, &format!(
            "'{}' (install ffmpeg and put it on PATH, or give --ffmpeg PATH)", o.bin))?;
        Ok(Ffmpeg { path: out.to_path_buf(), audio_hz, pipe })
    }
}

/// The ffprobe next to an ffmpeg binary (same directory, same suffix), else on PATH.
pub fn ffprobe_for(ffmpeg: &str) -> String {
    let p = Path::new(ffmpeg);
    if let Some(name) = p.file_name().and_then(|n| n.to_str()) {
        if name.contains("ffmpeg") {
            return p.with_file_name(name.replacen("ffmpeg", "ffprobe", 1)).to_string_lossy().into_owned();
        }
    }
    "ffprobe".into()
}

/// `mirrorctl transcode IN OUT`: the video re-encoded with libx265, everything else copied.
/// The colour tags come from `colour` (ffprobe's view of IN; unknown values default to full
/// range and BT.709 as in `args`); the chroma siting is passed on when ffprobe reports one.
pub fn transcode_args(inp: &Path, out: &Path, x: &X265, colour: &[(String, String)], o: &Options) -> Vec<String> {
    let mut a: Vec<String> = vec!["-hide_banner".into(), "-nostdin".into(), "-loglevel".into(), o.loglevel.clone(),
                                  "-stats".into(), "-i".into(), inp.to_string_lossy().into_owned(),
                                  "-map".into(), "0:v".into(), "-map".into(), "0:a?".into(),
                                  "-c:a".into(), "copy".into()];
    a.extend(x.args());
    let get = |k: &str, dflt: &str| -> String {
        colour.iter().find(|c| c.0 == k).map(|c| c.1.clone())
            .filter(|v| !v.is_empty() && v != "unknown" && v != "unspecified")
            .unwrap_or_else(|| dflt.into())
    };
    a.extend(["-color_range".into(), get("color_range", "pc"),
              "-color_primaries".into(), get("color_primaries", "bt709"),
              "-color_trc".into(), get("color_transfer", "bt709"),
              "-colorspace".into(), get("color_space", "bt709")]);
    let cl = get("chroma_location", "");
    if !cl.is_empty() {
        a.extend(["-chroma_sample_location".into(), cl]);
    }
    a.extend(["-f".into(), "matroska".into(), if o.overwrite { "-y" } else { "-n" }.into(),
              out.to_string_lossy().into_owned()]);
    a
}

/// `mirrorctl join`: the ffconcat list that puts B after A so that B's first video frame
/// lands `gap` seconds after A's first video frame (the gap the board's PTS had between
/// them). The concat demuxer places a file at the sum of the previous files' `duration`
/// minus the file's own start time, so A's duration is
///   gap + (A's first video ts - A's start) - (B's first video ts - B's start).
/// `a`, `b`: (format start_time, first video packet pts) in seconds.
pub fn concat_list(pa: &Path, pb: &Path, a: (f64, f64), b: (f64, f64), gap: f64) -> String {
    let q = |p: &Path| p.to_string_lossy().replace('\'', "'\\''");
    let dur = gap + (a.1 - a.0) - (b.1 - b.0);
    format!("ffconcat version 1.0\nfile '{}'\nduration {:.6}\nfile '{}'\n", q(pa), dur, q(pb))
}

/// (format start_time, first video packet pts) of a file, in seconds.
pub fn probe_starts(ffprobe: &str, f: &Path) -> Result<(f64, f64), String> {
    let run = |args: &[&str]| -> Result<String, String> {
        let out = Command::new(ffprobe).args(args).arg(f).output()
            .map_err(|e| format!("cannot run '{}': {}", ffprobe, e))?;
        if !out.status.success() {
            return Err(format!("ffprobe {}: {}", f.display(), String::from_utf8_lossy(&out.stderr).trim()));
        }
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    };
    let num = |s: &str| -> Result<f64, String> {
        s.split(|c: char| c == '\n' || c == ',').map(str::trim).find(|x| !x.is_empty())
            .and_then(|x| x.parse().ok())
            .ok_or_else(|| format!("ffprobe {}: no time in '{}'", f.display(), s.trim()))
    };
    let st = num(&run(&["-v", "error", "-show_entries", "format=start_time", "-of", "csv=p=0"])?)?;
    let v = num(&run(&["-v", "error", "-select_streams", "v:0", "-read_intervals", "%+#1",
                       "-show_entries", "packet=pts_time", "-of", "csv=p=0"])?)?;
    Ok((st, v))
}

/// ffprobe's colour fields of the first video stream of a file.
pub fn probe_colour(ffprobe: &str, f: &Path) -> Result<Vec<(String, String)>, String> {
    let out = Command::new(ffprobe)
        .args(["-v", "error", "-select_streams", "v:0", "-show_entries",
               "stream=codec_name,color_range,color_space,color_transfer,color_primaries,chroma_location",
               "-of", "default=noprint_wrappers=1"])
        .arg(f)
        .output()
        .map_err(|e| format!("cannot run '{}': {}", ffprobe, e))?;
    if !out.status.success() {
        return Err(format!("ffprobe {}: {}", f.display(), String::from_utf8_lossy(&out.stderr).trim()));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.split_once('=').map(|(k, v)| (k.trim().to_string(), v.trim().to_string())))
        .collect())
}

/// The live-view player.
#[derive(Clone, Debug, PartialEq)]
pub enum PlayerKind {
    Mpv,
    Ffplay,
}

#[derive(Clone, Debug)]
pub struct Player {
    pub bin: String,
    pub kind: PlayerKind,
}

impl Player {
    /// `--player PATH` (kind from its name: mpv, else ffplay-style), or the first of mpv,
    /// ffplay on PATH.
    pub fn find(given: Option<&str>) -> Result<Player, String> {
        if let Some(g) = given {
            let name = Path::new(g).file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
            let kind = if name.contains("mpv") { PlayerKind::Mpv } else { PlayerKind::Ffplay };
            return Ok(Player { bin: g.to_string(), kind });
        }
        for (name, kind) in [("mpv", PlayerKind::Mpv), ("ffplay", PlayerKind::Ffplay)] {
            if let Some(p) = crate::sys::find_on_path(name) {
                return Ok(Player { bin: p.to_string_lossy().into_owned(), kind });
            }
        }
        Err("no player found: install mpv or ffplay (ffmpeg), or give --player PATH".into())
    }

    /// Arguments: read MPEG-TS from stdin with little buffering; relabel 32/44.1 kHz audio
    /// (decoded as 48 kHz) to its true rate so it plays at the right speed.
    pub fn args(&self, audio_hz: Option<u32>) -> Vec<String> {
        let relabel = audio_hz.filter(|&h| h != DECODED_HZ);
        let mut a: Vec<String> = Vec::new();
        match self.kind {
            PlayerKind::Mpv => {
                a.extend(["--profile=low-latency", "--cache=no", "--demuxer-lavf-format=mpegts",
                          "--title=mirrorctl view", "--force-window=immediate", "--really-quiet"]
                         .map(String::from));
                if let Some(h) = relabel {
                    a.push(format!("--af=lavfi=[asetrate={}]", h));
                }
                a.push("-".into());
            }
            PlayerKind::Ffplay => {
                a.extend(["-hide_banner", "-loglevel", "warning", "-fflags", "nobuffer", "-flags",
                          "low_delay", "-framedrop", "-window_title", "mirrorctl view", "-f", "mpegts"]
                         .map(String::from));
                if let Some(h) = relabel {
                    a.extend(["-af".into(), format!("asetrate={0},asetpts=PTS*{0}/{1}", h, DECODED_HZ)]);
                }
                a.extend(["-i".into(), "pipe:0".into()]);
            }
        }
        a
    }

    pub fn spawn(&self, audio_hz: Option<u32>) -> Result<Pipe, String> {
        let mut cmd = Command::new(&self.bin);
        cmd.args(self.args(audio_hz)).stdout(Stdio::null()).stderr(Stdio::inherit());
        Pipe::spawn(cmd, &format!("the player '{}'", self.bin))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn opts(video: Video) -> Options {
        Options { bin: "ffmpeg".into(), loglevel: "warning".into(), overwrite: false, video }
    }

    fn full_709() -> VideoInfo {
        VideoInfo { profile_idc: 66, level_idc: 51, width: 1920, height: 1080, full_range: Some(true),
                    colour: Some((1, 1, 1)), chroma_loc: None }
    }

    #[test]
    fn ffmpeg_args_audio_only() {
        let o = opts(Video::Copy);
        let a = args(Path::new("rec.mkv"), 48_000, None, &o).join(" ");
        assert_eq!(a, "-hide_banner -nostdin -loglevel warning -f mpegts -i pipe:0 -map 0:v? -map 0:a \
                       -c:v copy -c:a flac -f matroska -n rec.mkv");
        let o = Options { overwrite: true, ..o };
        let a = args(Path::new("rec.mkv"), 44_100, None, &o).join(" ");
        assert!(a.contains("-map 0:a -c:v copy -af asetrate=44100,asetpts=PTS*44100/48000 -c:a flac"), "{}", a);
        assert!(a.ends_with("-y rec.mkv"));
        assert!(!a.contains("aresample"));
    }

    #[test]
    fn ffmpeg_args_video() {
        let a = args(Path::new("rec.mkv"), 48_000, Some(&full_709()), &opts(Video::Copy)).join(" ");
        assert!(a.contains("-c:v copy -color_range pc -color_primaries bt709 -color_trc bt709 -colorspace bt709 -c:a flac"),
                "{}", a);
        let mut lim = full_709();
        lim.full_range = Some(false);
        let a = args(Path::new("rec.mkv"), 48_000, Some(&lim), &opts(Video::Copy)).join(" ");
        assert!(a.contains("-color_range tv"), "{}", a);

        let x = X265 { crf: Some("16".into()), bitrate: None, preset: "slow".into(),
                       params: Some("tune=grain".into()) };
        let a = args(Path::new("rec.mkv"), 48_000, Some(&full_709()), &opts(Video::X265(x.clone()))).join(" ");
        assert!(a.contains("-c:v libx265 -preset slow -crf 16 -x265-params repeat-headers=1:tune=grain -color_range pc"), "{}", a);
        assert_eq!(x.cli_args().join(" "), "--preset slow --crf 16 --x265-params tune=grain");
        let x = X265 { crf: None, bitrate: Some("20M".into()), preset: "medium".into(), params: None };
        assert_eq!(x.args().join(" "), "-c:v libx265 -preset medium -b:v 20M -x265-params repeat-headers=1");
        let x = X265 { bitrate: None, ..x };
        assert_eq!(x.args().join(" "), "-c:v libx265 -preset medium -crf 18 -x265-params repeat-headers=1");
    }

    #[test]
    fn transcode_and_probe_helpers() {
        let x = X265 { crf: Some("20".into()), bitrate: None, preset: "fast".into(), params: None };
        let c = vec![("color_range".to_string(), "tv".to_string()), ("color_primaries".to_string(), "unknown".to_string())];
        let a = transcode_args(Path::new("a.mkv"), Path::new("b.mkv"), &x, &c, &opts(Video::X265(x.clone()))).join(" ");
        assert!(a.contains("-i a.mkv -map 0:v -map 0:a? -c:a copy -c:v libx265 -preset fast -crf 20 -x265-params repeat-headers=1 -color_range tv \
                            -color_primaries bt709 -color_trc bt709 -colorspace bt709 -f matroska -n b.mkv"), "{}", a);
        let c = vec![("chroma_location".to_string(), "center".to_string())];
        let a = transcode_args(Path::new("a.mkv"), Path::new("b.mkv"), &x, &c, &opts(Video::X265(x.clone()))).join(" ");
        assert!(a.contains("-colorspace bt709 -chroma_sample_location center -f matroska"), "{}", a);
        let mut v = full_709();
        v.chroma_loc = Some(1);
        let a = args(Path::new("rec.mkv"), 48_000, Some(&v), &opts(Video::X265(x.clone()))).join(" ");
        assert!(a.contains("-colorspace bt709 -chroma_sample_location center -c:a flac"), "{}", a);
        assert_eq!(ffprobe_for("ffmpeg"), "ffprobe");
        assert_eq!(ffprobe_for("/opt/ff/bin/ffmpeg.exe"), "/opt/ff/bin/ffprobe.exe");
        assert_eq!(ffprobe_for("/usr/bin/avconv"), "ffprobe");
    }

    #[test]
    fn concat_offsets() {
        // A starts at 0 with video at 0.016; B starts at 0 with video at 0; the board's PTS
        // had B's first frame 1.0 s after A's: A's duration 1.016
        let l = concat_list(Path::new("/r/a.mkv"), Path::new("/r/it's.mkv"), (0.0, 0.016), (0.0, 0.0), 1.0);
        assert_eq!(l, "ffconcat version 1.0\nfile '/r/a.mkv'\nduration 1.016000\nfile '/r/it'\\''s.mkv'\n");
    }

    #[test]
    fn player_args() {
        let p = Player::find(Some("/usr/local/bin/mpv")).unwrap();
        assert_eq!(p.kind, PlayerKind::Mpv);
        assert!(p.args(Some(48000)).last().unwrap() == "-");
        assert!(p.args(Some(44100)).contains(&"--af=lavfi=[asetrate=44100]".to_string()));
        let p = Player::find(Some("ffplay")).unwrap();
        let a = p.args(Some(32000)).join(" ");
        assert!(a.contains("-f mpegts -af asetrate=32000,asetpts=PTS*32000/48000 -i pipe:0"), "{}", a);
    }
}
