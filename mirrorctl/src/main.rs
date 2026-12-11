//! mirrorctl: the PC-side tool of fpga-video-mirror: board control (UDP 5000) and recording
//! of its MPEG-TS stream (`ts` or `rtx`) to MKV via ffmpeg. Protocol: docs/protocol.md.

mod cli;
mod ctl;
mod ffmpeg;
mod proto;
mod record;
mod rtx;
mod sys;
mod ts;

use proto::Format;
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
    let board = resolve(a.get("--board").unwrap_or("192.168.1.254"), ctrl_port)?;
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
        "record" => {
            expect_args(1)?;
            let format = match a.get("--format") {
                None => Format::Rtx,
                Some(f) => match Format::parse(f) {
                    Some(Format::Test) | None => return Err(format!("record --format: '{}' (rtx or ts)", f)),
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
            let o = record::Options {
                out: PathBuf::from(&a.positional[0]),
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
