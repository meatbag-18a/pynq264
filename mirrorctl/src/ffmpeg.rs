//! The child ffmpeg that turns the board's MPEG-TS (on its stdin) into MKV with FLAC audio.
//! A writer thread feeds the pipe so a slow ffmpeg never stalls the network receiver.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;

/// SMPTE 302M is always decoded as 48 kHz by ffmpeg (docs/protocol.md).
pub const DECODED_HZ: u32 = 48_000;

#[derive(Clone, Debug)]
pub struct Options {
    pub bin: String,
    pub loglevel: String,
    pub overwrite: bool,
}

/// ffmpeg's arguments for one output file. Audio: decode 302M (24-bit, labelled 48 kHz),
/// relabel to the true rate without resampling, encode FLAC (lossless, keeps the 24 bits).
/// Video, once the board sends it (Phase 7): copied as is.
///
/// The relabel is `asetrate=R,asetpts=PTS*R/48000`: asetrate changes the rate but also
/// scales the timestamps by 48000/R (ffmpeg 7.1: a 5.0 s 44.1 kHz recording got 5.436 s of
/// timestamps, i.e. 9 % gaps between FLAC frames); asetpts scales them back, so the board's
/// PTS (true time, gaps from lost datagrams included) are kept. tests/loopback.sh checks the
/// MKV's duration against its sample count.
pub fn args(out: &Path, audio_hz: u32, o: &Options) -> Vec<String> {
    let mut a: Vec<String> = vec![
        "-hide_banner", "-nostdin", "-loglevel", &o.loglevel,
        "-f", "mpegts", "-i", "pipe:0",
        "-map", "0:v?", "-map", "0:a",
        "-c:v", "copy",
    ]
    .into_iter()
    .map(String::from)
    .collect();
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

pub struct Ffmpeg {
    pub path: PathBuf,
    pub audio_hz: u32,
    child: Child,
    tx: Option<Sender<Vec<u8>>>,
    writer: Option<JoinHandle<Result<u64, String>>>,
    backlog: Arc<AtomicUsize>,
    pub bytes_queued: u64,
}

impl Ffmpeg {
    pub fn spawn(out: &Path, audio_hz: u32, o: &Options) -> Result<Ffmpeg, String> {
        let mut cmd = Command::new(&o.bin);
        cmd.args(args(out, audio_hz, o))
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit());
        crate::sys::own_process_group(&mut cmd);
        let mut child = cmd.spawn().map_err(|e| {
            format!("cannot run '{}': {} (install ffmpeg and put it on PATH, or give --ffmpeg PATH)", o.bin, e)
        })?;
        let mut stdin = child.stdin.take().expect("piped stdin");
        let (tx, rx) = channel::<Vec<u8>>();
        let backlog = Arc::new(AtomicUsize::new(0));
        let bl = backlog.clone();
        let writer = std::thread::spawn(move || {
            let mut n = 0u64;
            for chunk in rx {
                bl.fetch_sub(chunk.len(), Ordering::Relaxed);
                stdin.write_all(&chunk).map_err(|e| format!("writing to ffmpeg: {}", e))?;
                n += chunk.len() as u64;
            }
            stdin.flush().map_err(|e| format!("writing to ffmpeg: {}", e))?;
            Ok(n) // stdin dropped here: ffmpeg sees EOF
        });
        Ok(Ffmpeg { path: out.to_path_buf(), audio_hz, child, tx: Some(tx), writer: Some(writer),
                    backlog, bytes_queued: 0 })
    }

    /// Queue TS bytes. False if the writer has stopped (ffmpeg exited).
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

    /// Bytes queued but not yet taken by ffmpeg (it falling behind real time).
    pub fn backlog(&self) -> usize {
        self.backlog.load(Ordering::Relaxed)
    }

    /// Close ffmpeg's input and wait for it to finish the file.
    pub fn finish(mut self) -> Result<ExitStatus, String> {
        drop(self.tx.take());
        let w = self.writer.take().map(|h| h.join());
        let st = self.child.wait().map_err(|e| format!("waiting for ffmpeg: {}", e))?;
        match w {
            Some(Ok(Err(e))) if st.success() => Err(e),
            Some(Err(_)) => Err("ffmpeg writer thread panicked".into()),
            _ => Ok(st),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffmpeg_args() {
        let o = Options { bin: "ffmpeg".into(), loglevel: "warning".into(), overwrite: false };
        let a = args(Path::new("rec.mkv"), 48_000, &o).join(" ");
        assert_eq!(a, "-hide_banner -nostdin -loglevel warning -f mpegts -i pipe:0 -map 0:v? -map 0:a \
                       -c:v copy -c:a flac -f matroska -n rec.mkv");
        let o = Options { overwrite: true, ..o };
        let a = args(Path::new("rec.mkv"), 44_100, &o).join(" ");
        assert!(a.contains("-map 0:a -c:v copy -af asetrate=44100,asetpts=PTS*44100/48000 -c:a flac"), "{}", a);
        assert!(a.ends_with("-y rec.mkv"));
        assert!(!a.contains("aresample"));
    }
}
