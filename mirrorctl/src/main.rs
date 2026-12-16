//! mirrorctl: the PC-side tool of fpga-video-mirror: board control (UDP 5000), recording
//! of its MPEG-TS stream (`ts` or `rtx`) to MKV via ffmpeg (H.264 copied or x265, FLAC audio),
//! live view through mpv/ffplay, and x265 transcoding of copy recordings. Protocol:
//! docs/protocol.md.

mod cli;
mod ctl;
mod ffmpeg;
mod gate;
mod h264;
mod proto;
mod record;
mod rtx;
mod sys;
mod ts;

use ffmpeg::{Video, X265};
use proto::Format;
use std::path::Path;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, ToSocketAddrs};
use std::path::PathBuf;
use std::time::{Duration, Instant};

fn main() {
    std::process::exit(match real_main() {
        Ok(rc) => rc,
        Err(e) => {
            eprintln!("mirrorctl: {}", e);
            2
        }
    });
}

fn resolve(host: &str, port: u16) -> Result<SocketAddr, String> {
    (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("--board {}: {}", host, e))?
        .find(|a| a.is_ipv4())
        .ok_or_else(|| format!("--board {}: no IPv4 address", host))
}

/// --video copy|x265 and the x265 options.
fn video_mode(a: &cli::Args) -> Result<Video, String> {
    let x265_opts = ["--crf", "--bitrate", "--preset", "--x265-params"];
    match a.get("--video").unwrap_or("copy") {
        "copy" => {
            if let Some(o) = x265_opts.iter().find(|o| a.get(o).is_some()) {
                return Err(format!("{} goes with --video x265", o));
            }
            Ok(Video::Copy)
        }
        "x265" => Ok(Video::X265(x265_options(a)?)),
        v => Err(format!("--video: '{}' (copy or x265)", v)),
    }
}

fn x265_options(a: &cli::Args) -> Result<X265, String> {
    let crf = a.get("--crf").map(String::from);
    if let Some(c) = &crf {
        match c.parse::<f64>() {
            Ok(v) if (0.0..=51.0).contains(&v) => {}
            _ => return Err(format!("--crf: '{}' (0-51)", c)),
        }
    }
    let bitrate = a.get("--bitrate").map(String::from);
    if crf.is_some() && bitrate.is_some() {
        return Err("give --crf or --bitrate, not both".into());
    }
    if let Some(b) = &bitrate {
        let num = b.trim_end_matches(['k', 'K', 'm', 'M']);
        if num.is_empty() || num.parse::<f64>().is_err() {
            return Err(format!("--bitrate: '{}' (e.g. 20M or 8000k)", b));
        }
    }
    Ok(X265 { crf, bitrate, preset: a.get("--preset").unwrap_or("medium").to_string(),
              params: a.get("--x265-params").map(String::from) })
}

/// --later: rec.mkv is recorded as rec.src.mkv; the script transcodes it to rec.mkv.
fn later_source_path(fin: &Path) -> PathBuf {
    record::tagged_path(fin, "src")
}

/// `mirrorctl join A.mkv B.mkv OUT.mkv --gap-90k N`: B after A in one file (stream copy),
/// B's first video frame N/90000 s after A's (the board's PTS gap), colour tags from A.
fn join(a: &cli::Args) -> Result<i32, String> {
    if a.positional.len() != 3 {
        return Err("join: give A.mkv B.mkv OUT.mkv --gap-90k N".into());
    }
    let gap: u64 = a.get("--gap-90k").ok_or("join: --gap-90k N is needed (from the record summary/script)")?
        .parse().map_err(|_| "--gap-90k: a number".to_string())?;
    let (pa, pb, out) = (Path::new(&a.positional[0]), Path::new(&a.positional[1]), Path::new(&a.positional[2]));
    let bin = a.get("--ffmpeg").unwrap_or("ffmpeg").to_string();
    let probe = ffmpeg::ffprobe_for(&bin);
    let sa = ffmpeg::probe_starts(&probe, pa)?;
    let sb = ffmpeg::probe_starts(&probe, pb)?;
    let colour = ffmpeg::probe_colour(&probe, pa).unwrap_or_default();
    let abs = |p: &Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    let list = ffmpeg::concat_list(&abs(pa), &abs(pb), sa, sb, gap as f64 / 90000.0);
    let lpath = record::tagged_path(out, "concat").with_extension("txt");
    std::fs::write(&lpath, &list).map_err(|e| format!("{}: {}", lpath.display(), e))?;
    let get = |k: &str, d: &str| colour.iter().find(|c| c.0 == k).map(|c| c.1.clone())
        .filter(|v| !v.is_empty() && v != "unknown").unwrap_or_else(|| d.into());
    let mut args: Vec<String> = ["-hide_banner", "-nostdin", "-loglevel",
                                 a.get("--ffmpeg-loglevel").unwrap_or("warning"),
                                 "-f", "concat", "-safe", "0", "-i"].iter().map(|s| s.to_string()).collect();
    args.push(lpath.to_string_lossy().into_owned());
    args.extend(["-map", "0", "-c", "copy"].map(String::from));
    args.extend(["-color_range".into(), get("color_range", "pc"), "-color_primaries".into(), get("color_primaries", "bt709"),
                 "-color_trc".into(), get("color_transfer", "bt709"), "-colorspace".into(), get("color_space", "bt709")]);
    args.extend(["-f".into(), "matroska".into(), if a.flag("--force") { "-y" } else { "-n" }.into(),
                 out.to_string_lossy().into_owned()]);
    if !a.flag("--quiet") {
        eprintln!("mirrorctl: {} {}\n{}", bin, args.join(" "), list.trim_end());
    }
    let st = std::process::Command::new(&bin).args(&args).status()
        .map_err(|e| format!("cannot run '{}': {}", bin, e))?;
    let _ = std::fs::remove_file(&lpath);
    if st.success() {
        println!("wrote {} ({} + {})", out.display(), pa.display(), pb.display());
        Ok(0)
    } else {
        println!("ffmpeg FAILED for {} ({})", out.display(), st);
        Ok(1)
    }
}

/// `mirrorctl transcode IN OUT`: no board involved.
fn transcode(a: &cli::Args) -> Result<i32, String> {
    if a.positional.len() != 2 {
        return Err("transcode: give IN.mkv OUT.mkv".into());
    }
    if a.get("--video").map(|v| v != "x265").unwrap_or(false) {
        return Err("transcode: the video becomes x265 (--video x265 or nothing)".into());
    }
    let x = x265_options(a)?;
    let (inp, out) = (Path::new(&a.positional[0]), Path::new(&a.positional[1]));
    if !inp.is_file() {
        return Err(format!("transcode: {} not found", inp.display()));
    }
    let o = ffmpeg::Options {
        bin: a.get("--ffmpeg").unwrap_or("ffmpeg").to_string(),
        loglevel: a.get("--ffmpeg-loglevel").unwrap_or("warning").to_string(),
        overwrite: a.flag("--force"),
        video: Video::X265(x.clone()),
    };
    let colour = match ffmpeg::probe_colour(&ffmpeg::ffprobe_for(&o.bin), inp) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("mirrorctl: {} (colour tags: full range, BT.709)", e);
            Vec::new()
        }
    };
    let args = ffmpeg::transcode_args(inp, out, &x, &colour, &o);
    if !a.flag("--quiet") {
        eprintln!("mirrorctl: {} {}", o.bin, args.join(" "));
    }
    let st = std::process::Command::new(&o.bin)
        .args(&args)
        .status()
        .map_err(|e| format!("cannot run '{}': {}", o.bin, e))?;
    if st.success() {
        println!("wrote {} (HEVC, audio copied)", out.display());
        Ok(0)
    } else {
        println!("ffmpeg FAILED for {} ({})", out.display(), st);
        Ok(1)
    }
}

fn real_main() -> Result<i32, String> {
    let a = cli::parse(std::env::args().skip(1))?;
    if a.flag("--help") || a.flag("-h") {
        print!("{}", cli::USAGE);
        return Ok(0);
    }
    if a.flag("--version") {
        println!("mirrorctl {}", env!("CARGO_PKG_VERSION"));
        return Ok(0);
    }
    let Some(cmd) = a.command.clone() else {
        eprint!("{}", cli::USAGE);
        return Ok(2);
    };
    let ctrl_port: u16 = match a.get("--ctrl-port").or(a.global_get("--port")) {
        Some(v) => v.parse().map_err(|_| format!("--port: bad value '{}'", v))?,
        None => 5000,
    };
    let board = resolve(a.get("--board").unwrap_or("192.168.2.254"), ctrl_port)?;
    let bind: IpAddr = match a.get("--bind") {
        Some(v) => v.parse().map_err(|_| format!("--bind: '{}' is not an IP address", v))?,
        None => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
    };
    let timeout = Duration::from_millis(a.num("--timeout", 1000u64)?);
    let retries = a.num("--retries", 3u32)?;
    let stream_port: u16 = match a.local.get("--port").and_then(|v| v.last()) {
        Some(v) => v.parse().map_err(|_| format!("--port: bad value '{}'", v))?,
        None => a.num("--stream-port", 5004u16)?,
    };
    if cmd == "transcode" {
        return transcode(&a);
    }
    if cmd == "join" {
        return join(&a);
    }
    let ctl = ctl::Ctl::new(board, bind, timeout, retries)?;
    let expect_args = |n: usize| -> Result<(), String> {
        if a.positional.len() != n {
            Err(format!("{}: expected {} argument(s), got {} (see --help)", cmd, n, a.positional.len()))
        } else {
            Ok(())
        }
    };
    let print_reply = |r: Result<proto::Reply, String>, json: bool| -> i32 {
        match r {
            Ok(r) => {
                println!("{}", if json { r.to_json() } else { r.text.clone() });
                if r.ok { 0 } else { 1 }
            }
            Err(e) => {
                eprintln!("mirrorctl: {}", e);
                1
            }
        }
    };

    match cmd.as_str() {
        "status" => {
            expect_args(0)?;
            Ok(print_reply(ctl.request("status"), a.flag("--json")))
        }
        "stop" => {
            expect_args(0)?;
            Ok(print_reply(ctl.request("stop"), false))
        }
        "set" => {
            let c = proto::set_cmd(&a.positional)?;
            Ok(print_reply(ctl.request(&c), false))
        }
        "send" => {
            if a.positional.is_empty() {
                return Err("send: give the request text".into());
            }
            Ok(print_reply(ctl.request(&a.positional.join(" ")), a.flag("--json")))
        }
        "start" => {
            expect_args(0)?;
            let fmt = match a.get("--format") {
                Some(f) => Some(Format::parse(f).ok_or_else(|| format!("--format: '{}'", f))?),
                None => None,
            };
            let port = if a.local.contains_key("--port") || a.global.contains_key("--stream-port") {
                Some(stream_port)
            } else {
                None
            };
            let seconds: Option<f64> = a.get("--seconds").map(|s| s.parse().map_err(|_| format!("--seconds: '{}'", s))).transpose()?;
            sys::install_interrupt_handler();
            let r = ctl.request(&proto::start_cmd(port, fmt));
            let rc = print_reply(r.clone(), false);
            if rc != 0 {
                return Ok(rc);
            }
            eprintln!("keeping the stream alive (keepalive every 1 s); Ctrl-C stops it");
            let t0 = Instant::now();
            let mut last = Instant::now();
            loop {
                std::thread::sleep(Duration::from_millis(50));
                if sys::interrupts() > 0 || seconds.map(|s| t0.elapsed().as_secs_f64() >= s).unwrap_or(false) {
                    break;
                }
                if last.elapsed() >= Duration::from_secs(1) {
                    last = Instant::now();
                    ctl.send_only("keepalive")?;
                    for rep in ctl.drain() {
                        if !rep.ok {
                            eprintln!("board: {}", rep.text);
                            if rep.verb() == "idle" || rep.verb() == "not-owner" {
                                eprintln!("mirrorctl: the stream was stopped or taken over");
                                return Ok(1);
                            }
                        }
                    }
                }
            }
            Ok(print_reply(ctl.request("stop"), false))
        }
        "record" | "view" => {
            let view_only = cmd == "view";
            expect_args(if view_only { 0 } else { 1 })?;
            let format = match a.get("--format") {
                None => Format::Rtx,
                Some(f) => match Format::parse(f) {
                    Some(Format::Test) | None => return Err(format!("{} --format: '{}' (rtx or ts)", cmd, f)),
                    Some(x) => x,
                },
            };
            let seconds: Option<f64> = a.get("--seconds").map(|s| s.parse().map_err(|_| format!("--seconds: '{}'", s))).transpose()?;
            let audio_rate: Option<u32> = a.get("--audio-rate").map(|s| s.parse().map_err(|_| format!("--audio-rate: '{}'", s))).transpose()?;
            if let Some(r) = audio_rate {
                if !(8000..=192_000).contains(&r) {
                    return Err(format!("--audio-rate: {} Hz?", r));
                }
            }
            let drop = a.num("--drop", 0.0f64)?;
            if !(0.0..1.0).contains(&drop) {
                return Err("--drop: a fraction in [0, 1)".into());
            }
            let video = video_mode(&a)?;
            let mut out = if view_only { None } else { Some(PathBuf::from(&a.positional[0])) };
            let mut later = None;
            let mut ff_video = video.clone();
            if a.flag("--later") {
                let Video::X265(x) = &video else {
                    return Err("--later goes with --video x265 (record a copy now, transcode later)".into());
                };
                let fin = out.take().ok_or("view: --later is for record")?;
                out = Some(later_source_path(&fin));
                later = Some((fin, x.clone()));
                ff_video = Video::Copy;
            }
            let view = if view_only || a.flag("--view") {
                Some(ffmpeg::Player::find(a.get("--player"))?)
            } else {
                None
            };
            let auto = match (&ff_video, view_only) {
                (Video::X265(_), false) => Some(record::AutoSwitch {
                    backlog: a.num("--switch-backlog-mb", 64usize)? << 20,
                    after_frames: a.get("--test-switch-after-frames").map(|v| v.parse())
                        .transpose().map_err(|_| "--test-switch-after-frames: a number".to_string())?,
                    split_anywhere: a.flag("--test-split-anywhere"),
                }),
                _ => None,
            };
            let o = record::Options {
                auto,
                out,
                later,
                view,
                max_backlog: a.num("--max-backlog-mb", 2048usize)? << 20,
                format,
                stream_port,
                bind,
                seconds,
                ts_out: a.get("--ts").map(PathBuf::from),
                set: a.all("--set"),
                audio_rate,
                ff: ffmpeg::Options {
                    bin: a.get("--ffmpeg").unwrap_or("ffmpeg").to_string(),
                    loglevel: a.get("--ffmpeg-loglevel").unwrap_or("warning").to_string(),
                    overwrite: a.flag("--force"),
                    video: ff_video,
                },
                wait_s: a.num("--wait", 5.0)?,
                idle_s: a.num("--idle", 3.0)?,
                pmt_wait_s: 2.0,
                rtx: rtx::Config {
                    retry_us: a.num("--retry-ms", 40u64)? * 1000,
                    give_up_us: a.num("--give-up-ms", 1500u64)? * 1000,
                    ..rtx::Config::default()
                },
                rcvbuf: a.num("--rcvbuf", 32usize << 20)?,
                drop,
                quiet: a.flag("--quiet"),
            };
            sys::install_interrupt_handler();
            Ok(record::run(&ctl, &o))
        }
        other => Err(format!("unknown command '{}' (see --help)", other)),
    }
}
