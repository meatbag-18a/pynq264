# mirrorctl

The PC-side tool for the board: it controls the board (UDP port 5000), records its stream
and shows it live. It does the following:

- `status`, `set`, `start` (keeps the stream alive and sends `stop` on Ctrl-C), and `stop`.
- `record`: receives the board's MPEG-TS in either format. `rtx` (the default) re-requests
  lost datagrams; `ts` is plain MPEG-TS.
  - It pipes the TS into `ffmpeg`, which writes MKV with **FLAC audio** at the source's true
    sample rate, and the mode A **H.264 video** (Phase 7):
    - `--video copy` (the default): the board's H.264 bit for bit;
    - `--video x265`: re-encoded with libx265 (`--crf` or `--bitrate`, `--preset`,
      `--x265-params`). If x265 can't keep up, mirrorctl switches to copy by itself at the
      next IDR and writes a script that finishes the job afterwards. With `--later` it records
      a copy from the start and transcodes afterwards.
  - Optionally it also saves the raw TS (`--ts`) and shows the stream live (`--view`).
- `view`: shows the stream live in mpv or ffplay, without recording.
- `transcode`: re-encodes a copy recording's video with x265 (no board needed).
- `join`: puts two parts of a recording into one file with continuous timestamps (used by
  the script that mirrorctl writes after an automatic switch).

The protocol is specified in [`docs/protocol.md`](../docs/protocol.md). Mode B (JPEG-LS,
FFV1 output; PLAN.md §4a) comes with Phase 8.

The program is written in Rust using the standard library only: it has no crates and builds
offline.

## Build (on the recording PC)

You need a Rust toolchain (rustc and cargo 1.70 or newer) and `ffmpeg` on `PATH`. ffmpeg
must have the s302m decoder, the FLAC encoder and the Matroska muxer, which every
distribution build includes. Also:

- `--video x265` and `transcode` need ffmpeg built with **libx265** (`ffmpeg -encoders | grep
  libx265`; Debian/Ubuntu and gyan.dev builds have it; Fedora's `ffmpeg-free` does not, use
  RPM Fusion's `ffmpeg`), and `ffprobe` (shipped with ffmpeg) for `transcode`.
- `view` and `--view` need **mpv** or **ffplay** (part of ffmpeg on most systems; Fedora:
  RPM Fusion) on `PATH`, or `--player PATH`.

Tested on the dev VM with ffmpeg 7.1 (Debian 13); any ffmpeg 5.1 or newer should do. mpv was
not available there: the mpv arguments are untested (ffplay was run headless).

```sh
cd mirrorctl
cargo build --release          # -> target/release/mirrorctl (mirrorctl.exe on Windows)
cargo test                     # unit tests (no network, no ffmpeg needed)
```

| System | Toolchain | ffmpeg |
|---|---|---|
| Debian 13 / Ubuntu 24.04+ | `sudo apt install rustc cargo` | `sudo apt install ffmpeg` |
| Older Debian/Ubuntu | rustup (below) if `rustc --version` < 1.70 | `sudo apt install ffmpeg` |
| Fedora | `sudo dnf install rust cargo` | `sudo dnf install ffmpeg-free` (has s302m, FLAC, MKV); or ffmpeg from RPM Fusion |
| Windows 10/11 | rustup-init.exe from https://rustup.rs (the MSVC toolchain also needs the "Desktop development with C++" Build Tools) | a static build (e.g. gyan.dev "release essentials"); add its `bin` folder to `PATH` |
| Any | rustup: `curl https://sh.rustup.rs -sSf \| sh` | |

On the dev VM, `pynq/install.sh debs` installs the pinned Debian `rustc` and `cargo`
(`pynq/debs.txt`).

## Network setup

The board is at **192.168.2.254/24**, compiled in, with no DHCP. Connect it with a direct
cable to an Ethernet port on the recording PC.

1. Give that port a static address in 192.168.2.0/24 (not .254), e.g. 192.168.2.100/24, with
   no gateway.
   - Linux (NetworkManager):
     `nmcli con add type ethernet ifname enp3s0 con-name board ipv4.method manual ipv4.addresses 192.168.2.100/24`
   - Windows: Settings → Network → Ethernet → IP assignment → Manual.
2. Check the link: `ping 192.168.2.254`.
3. Allow **inbound UDP to port 5004 from 192.168.2.254** through the PC's firewall.
   - Control replies don't need a rule: they come back to the port the request was sent
     from, which stateful firewalls already accept.
   - The stream is a new inbound flow, so it does need the rule.

   - nftables (Debian; assumes an `inet filter` table with an `input` chain, as in Debian's
     default `/etc/nftables.conf`):
     ```sh
     sudo nft add rule inet filter input ip saddr 192.168.2.254 udp dport 5004 accept
     ```
     The rule is lost at reboot. To keep it, add the same line to the `input` chain in
     `/etc/nftables.conf`.
   - ufw (Ubuntu):
     ```sh
     sudo ufw allow proto udp from 192.168.2.254 to any port 5004
     ```
   - firewalld (Fedora):
     ```sh
     sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.2.254" port port="5004" protocol="udp" accept'
     sudo firewall-cmd --reload
     ```
   - Windows (an administrator PowerShell):
     ```powershell
     New-NetFirewallRule -DisplayName "mirrorctl stream" -Direction Inbound -Protocol UDP -LocalPort 5004 -RemoteAddress 192.168.2.254 -Action Allow
     ```
     Windows may also ask on the first run to allow `mirrorctl.exe`. Allow it on the network
     type that the board's Ethernet port has: a direct cable is usually "Public" unless you
     change it.
4. Socket receive buffer (Linux): mirrorctl asks for 32 MB, but Linux caps the request at
   `net.core.rmem_max` (often 208 KB). The 4 Mb/s audio stream is fine with that; the
   240 Mb/s video rate later is not. Raise the limit:
   ```sh
   sudo sysctl -w net.core.rmem_max=33554432
   echo net.core.rmem_max=33554432 | sudo tee /etc/sysctl.d/90-mirrorctl.conf
   ```
   mirrorctl prints the buffer size it actually got when it starts (Linux reports double the
   usable size).

If the PC has more than one interface, `--bind 192.168.2.100` makes mirrorctl send from that
address. The board streams to the address that `start` came from.

## Usage

```sh
mirrorctl status                      # board status (key=value; --json for JSON)
mirrorctl set synth_fs=44100          # settings for the next start (see docs/protocol.md)
mirrorctl record rec.mkv              # rtx stream -> rec.mkv until Ctrl-C
mirrorctl record rec.mkv --seconds 60 --ts rec.ts
mirrorctl record rec.mkv --format ts  # plain TS, no retransmission
mirrorctl record rec.mkv --set source=pl --set ts_rate=4000000
mirrorctl record rec.mkv --view       # record and watch
mirrorctl record --video x265 --crf 18 --preset slow rec.mkv
mirrorctl record --video x265 --bitrate 20M rec.mkv
mirrorctl record --video x265 --crf 16 --x265-params tune=grain rec.mkv
mirrorctl record --video x265 --crf 16 --preset slower --later rec.mkv
#   -> rec.src.mkv now (copy) and rec.transcode.sh; run that afterwards for rec.mkv
mirrorctl transcode rec.src.mkv rec.mkv --crf 16 --preset slower
mirrorctl view                        # live view only (mpv or ffplay); close it or Ctrl-C
mirrorctl start --format ts           # stream for another player; Ctrl-C stops it
#   ...meanwhile, in another terminal: ffplay udp://@:5004  (or vlc udp://@:5004)
mirrorctl stop
mirrorctl --board 192.168.2.254 --port 5000 --stream-port 5004 --bind 192.168.2.100 status
```

`mirrorctl --help` lists every option. Option position matters for `--port`:

- before the command, `--port` is the board's control port (also available as
  `--ctrl-port`);
- after `start` or `record`, `--port` is the stream port on this PC (the same as
  `--stream-port`).

What `record` does:

- **Ctrl-C** stops a recording cleanly. In `rtx` format mirrorctl stops accepting new data,
  waits up to 2 s for outstanding re-sends, sends `stop`, then lets ffmpeg finish the file. A
  second Ctrl-C skips the wait.
- **Ends on a PES boundary.** Wherever a recording stops (`--seconds`, Ctrl-C, the board
  stopping), the TS is cut between datagrams, usually inside an audio PES. mirrorctl holds
  back the packets of a PES until it is complete and drops an incomplete last one (the
  summary says `end: trimmed ...`), so the MKV and the `--ts` file decode without ffmpeg's
  "s302m frame has invalid header" for the last block.
- **Audio rate.** The board sends 32 kHz and 44.1 kHz audio as SMPTE 302M with its true
  timing. ffmpeg's s302m decoder calls every stream 48 kHz, so mirrorctl relabels the audio
  without resampling (`asetrate`; samples are unchanged). It gets the true rate in this
  order:
  1. the PMT's `PMAI` descriptor (per stream);
  2. the board's `status` (`aud_hz`);
  3. `--audio-rate`, which overrides both.

  If the rate changes during a recording, a new file is started: `rec-2.mkv`, `rec-3.mkv`,
  and so on. Its audio continues without a gap; its video starts at the next IDR.
- **Video starts at an IDR.** The file starts at the first access unit with the
  random-access indicator (or an IDR slice) and an SPS; everything before it is dropped
  (the summary says how much), the audio starts at its next PES. Timestamps come from the
  TS PTS, so A/V sync is the board's.
- **Colour tags.** mirrorctl reads the SPS's VUI and tags the MKV (Matroska Colour) with its
  range, **full unless the VUI says limited**, and primaries/transfer/matrix, **BT.709 unless
  it says otherwise**. With x265 the same values also go into the HEVC VUI, so full range
  survives the re-encode (players then show the right levels). The chroma siting
  (`chroma_sample_loc_type`; the board signals 1, centre of the 2 × 2 block) is passed as
  `-chroma_sample_location` when the VUI has it (ffmpeg 7.1 also carries it over by itself).
- **x265 too slow: automatic switch to copy.** x265 at slow presets may not keep up with
  1080p30 on every PC. ffmpeg then falls behind and the TS queues in memory. When x265 is
  `--switch-backlog-mb` behind (default 64 MB, about 2 s at 240 Mb/s), mirrorctl switches at
  the **next IDR**. That is within 10 frames (0.33 s at 30 fps), and from then on the queue
  grows only by that much.
  - Everything before that IDR stays in the x265 file. ffmpeg finishes encoding its queue
    in the background, and the file is renamed `rec.part1.mkv` at the end.
  - From the IDR on, the board's H.264 is copied into `rec.part2.src.mkv`, starting with
    PAT/PMT and SPS/PPS + IDR. Audio PESs that began before the IDR finish in part 1; part 2's
    audio starts at the next PES. No frame or sample is lost or doubled.
  - At the end, mirrorctl writes `rec.join.sh` (`rec.join.cmd` on Windows) and says so.
    The script does two things:
    - it runs `mirrorctl transcode` on part 2 with the same x265 settings (`rec.part2.mkv`);
    - it runs `mirrorctl join rec.part1.mkv rec.part2.mkv rec.mkv --gap-90k N`. This puts
      part 2 after part 1 with the ffmpeg concat demuxer (stream copy), so that part 2's
      first frame lands exactly N/90000 s after part 1's first frame. N is the board's PTS
      difference, recorded by mirrorctl. Timestamps stay continuous, and the colour tags
      are kept.
  - Delete the `.part*` files once `rec.mkv` is checked.
  - x265 always gets `repeat-headers=1` (VPS/SPS/PPS before every keyframe) so that the two
    x265 parts can be joined. Your `--x265-params` come after it.
  - mirrorctl does not switch back to x265 once the queue has drained: that would need a
    third part and a longer join chain, for little gain.
  - `--max-backlog-mb` (default 2048) remains the hard stop. It now applies to the file
    being written (copy after a switch), so it is reached only if even copy can't keep up,
    i.e. the disk is too slow.
- **`--later`** decides up front instead: it records `--video copy` to `rec.src.mkv` (about
  108 GB per hour at 240 Mb/s, shown at the start) and writes `rec.transcode.sh`
  (`rec.transcode.cmd` on Windows). That script runs `mirrorctl transcode rec.src.mkv
  rec.mkv` with the x265 options given. Delete `rec.src.mkv` yourself once the transcode is
  checked.
- `transcode` keeps the source's colour tags (from ffprobe; unknown means full range,
  BT.709) and chroma siting (if ffprobe reports one) and copies the audio.
- **Live view** (`view`, `record --view`) pipes the received TS into mpv (preferred) or
  ffplay, whichever is on `PATH`, with low-latency options and 32/44.1 kHz audio relabelled.
  The player is fed from a separate queue: if it falls behind by 32 MB, data for it is
  dropped (the summary counts it); the recording is never held up. Closing the player ends
  `view`; with `record --view` the recording carries on.
- **Summary.** At the end mirrorctl prints:
  - datagrams received, lost, recovered, unrecovered, duplicate and late;
  - NACK counts;
  - continuity-counter (CC) errors;
  - the audio rate and where it came from;
  - the files written.
- **Exit status:**

  | Status | Meaning |
  |---|---|
  | 0 | OK |
  | 1 | error |
  | 2 | usage error |
  | 3 | the file was written, but the stream had losses: rtx datagrams not recovered, or continuity-counter errors (the summary lists them per PID) |

## Troubleshooting

- **`no reply from 192.168.2.254:5000`**: the board is not reachable.
  - Check the cable, the link LEDs, the PC's address (192.168.2.x/24) and
    `ping 192.168.2.254`.
  - Check that pump is running (UART).
- **`no datagram from the board within 5 s`**: the board accepted `start`, so the control
  path works, but the stream doesn't arrive. This is almost always the firewall: allow
  inbound UDP 5004 from 192.168.2.254 (above). With several interfaces, use `--bind` with
  the board-side address.
- **Losses in `ts` format** show as CC errors and gaps in the audio. Plain TS has no
  retransmission; use `--format rtx` (the default).
- **rtx losses stay `UNRECOVERED`**:
  - Make the socket buffer larger (`net.core.rmem_max`, above).
  - Check `netstat -su` (Linux) for "receive buffer errors".
  - The board can re-send only about the last 48000 datagrams (2.1 s at 240 Mb/s;
    `expired` in the summary).
  - Avoid other heavy traffic on the PC during a recording.
- **`ffmpeg fell behind`** / **`ffmpeg is slower than the stream`**: the PC can't encode as
  fast as the stream arrives. Audio-only and `--video copy` are far below real time on any
  PC; x265 may not be (above). A short burst at the start (up to ~2 s of stream) is mirrorctl
  holding the TS until it knows the audio rate.
- **`waiting for an IDR to start the file`** in the progress lines for more than a second:
  the board sends an IDR every 10 frames by default; with a long IDR interval (`set idr=`)
  the start takes longer. Nothing is written until one arrives.
- **The audio plays at the wrong speed in a file made by something other than mirrorctl**
  (e.g. `ffmpeg -i udp://...`): that is the 44.1/32 kHz relabel. Use mirrorctl, or add
  `-af asetrate=44100,asetpts=PTS*44100/48000`.

## Tests

- `cargo test` (unit tests) covers:
  - protocol formatting and parsing against the examples in `docs/protocol.md`;
  - the rtx receiver: reordering, NACKs, retry and give-up, `expired`, 2^32 wrap, and
    simulated loss, NACK loss, duplication and reordering;
  - the PAT/PMT/PMAI parser, using the board's PMT bytes as a fixture;
  - the output-segment split at a rate change;
  - the ffmpeg arguments.
- `mirrorctl/tests/loopback.sh` (from the repository root) builds the board's stream code
  for the host (`sw/pump/test/pumphost.c`) and records from it over 127.0.0.1 with injected
  loss. Each recording is checked with `sw/pump/test/check_ts.py --strict-end` and
  `mirrorctl/tests/check_mkv.py`: FLAC, 2 channels, the right rate and 24-bit samples,
  bit-exact against the synthetic source; the TS ends on a PES boundary and neither ffmpeg
  (the checker's nor mirrorctl's) reports a decode error. The cases are:
  - rtx at 48, 44.1 and 32 kHz;
  - ts at 48 and 44.1 kHz;
  - a recording stopped by SIGINT.
- `mirrorctl/tests/loopback_video.sh` (from the repository root; needs ffmpeg with libx264
  and libx265) tests the video path without the board. ffmpeg makes small synthetic mode-A
  TS files (H.264 Baseline on PID 0x100 with the random-access indicator on IDRs, SPS/PPS
  before each IDR, IDR every 10 frames; 24-bit SMPTE 302M on PID 0x101); a stand-in board
  (`tests/fakeboard.py`, the control protocol plus `ts`/`rtx` streaming with NACKs) sends one
  over 127.0.0.1; `tests/check_video.py` checks the MKV: H.264 bit-exact (NAL units, and
  decoded frame MD5s), starting with SPS + IDR, audio sample-exact, A/V offset kept,
  Matroska colour tags; for x265 the HEVC VUI, full-range luma and PSNR. Cases:
  - copy, `ts`, joined mid-GOP (the file starts at the next IDR);
  - copy, 1920x1080, `rtx` with 12 lost datagrams recovered;
  - copy of a limited-range source (tagged limited);
  - x265 with `--crf`; x265 with `--bitrate --later`, then the written script;
  - the automatic switch, forced after 25 frames by a test-only option
    (`--test-switch-after-frames`). The switch must come at the IDR of frame 30, part 2 must
    be a bit-exact copy, and after the join script the result must have all 89 frames
    once, in order: each frame matches its source frame better than the neighbouring source
    frames, PTS are continuous, audio is sample-exact, and the colour tags are right;
  - the same, split at a non-IDR on purpose (`--test-split-anywhere`): the check must fail;
  - `record --view` and `view` with a stand-in player;
  - a broken stream (one video TS packet removed): mirrorctl must report the CC error and
    exit 3, and the checker must fail.
