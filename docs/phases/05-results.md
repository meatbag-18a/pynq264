# Phase 5 results

## F2/F3: PS-side MPEG-TS mux, control protocol, retransmission (2026-12-11)

Host-tested; **not yet run on the board** (procedure below, `tools/p5_board_test.sh`).

### What was built
- **MPEG-TS mux** (`sw/pump/ts.c`, `s302m.c`, `mux.c`): one program; PAT + PMT every 100 ms;
  SMPTE 302M audio on PID 0x101 (stream_type 0x06 + `BSSD` registration, plus a `PMAI`
  descriptor with the true sample rate), one PES per PL audio block with the block's PTS;
  PCR on the audio PID (base from the 90 kHz capture clock, extension 0, ≤ ~30 ms apart,
  adaptation-only PCR packets when there is no audio); null packets pad to a constant
  `ts_rate`; continuity counters; PMT version bump before the first PES at a new rate.
  Video PID 0x100 reserved for Phase 7.
- **Stream engine** (`tss.c`, `tsnet.c`): 7 TS packets per datagram built into DDR slots
  (0x06000000, 49152 × 1344 B), sent as a CPU-built header buffer plus one GEM descriptor
  pointing at the slot; a datagram leaves when its TS time has come (constant rate).
- **Formats** (`docs/protocol.md`): `ts` (plain 1316-byte TS datagrams) and `rtx` (16-byte
  `PMTS` header: version, flags, header length, 32-bit sequence number, stream id). rtx keeps
  the slots as the re-send window (48128 datagrams = 2.1 s at 240 Mb/s), queues NACKed
  ranges (64), re-sends zero-copy from the slots under a token-bucket limit (`rtx_mbps`,
  default 300), counts NACKs / re-sends / expired / queue-full.
- **Control port** (`ctrl.c`): `status`, `set key=value ...` (port, format, source, ts_rate,
  rtx_mbps, delay_ms, synth_fs), `start [port] [ts|rtx|test]`, `stop`, `keepalive` (5 s
  timeout, any request from the peer counts), `nack first [count] ...`, `help`. The Phase 0
  test stream stays available as format `test`; UART `tput`/`stop` unchanged, new UART `ts`.
- **Audio sources** (`capture.c`): the PL capture engine through F1's `capture_regs.h`
  (switched over from placeholders once 5473c52 landed), and a **synthetic source**
  (`synth.c`) that writes the same ring format and index (gen_pcm_test.py's xorshift PCM at
  −24 dBFS, 192-sample blocks, PTS = start + ⌊k·90000/fs⌋, B/C bits), so the whole PS
  pipeline runs without the capture bitstream.
- **PC tools** (stdlib only): `tools/udprecv.py` (`--format ts|rtx` → file, NACKs, re-NACK every
  40 ms, give up after 1.5 s, in-order writing, `--drop` for deliberate loss),
  `tools/pumpctl.py` (`set`, `start --format`, `run --format ts|rtx --out`).
- **Host build** (`sw/pump/test/pumphost.c`): the same ctrl/mux/rtx/capture code over
  sockets (`udp`, with injected loss of datagrams and NACKs) or into a file with a simulated
  clock (`file`).

### Design decisions
- **Where 302M packing happens:** in the CPU, from the ring (after cache invalidation) into
  a PES buffer, then into the DDR slot. 302M rewrites every sample byte (bit reversal,
  V/U/C/F interleave), so the ring words can't be sent as they are; at ~3 Mb/s of TS this
  costs little. Only the audio payload is CPU-written; re-sends are zero-copy. Video (Phase 7)
  is meant to be zero-copy from the encoder ring (CPU-built TS/PES headers, GEM gathering
  184-byte pieces); that needs more than `GEM_MAX_SEG` (6) descriptors per 7-packet datagram
  or a PL TS packetizer: to decide in Phase 7.
- **44.1/32 kHz:** SMPTE 302M is 48 kHz only; ffmpeg's s302m decoder always reports 48000 Hz,
  and ffmpeg resamples to 48 kHz before its encoder. Checked: Blu-ray LPCM in TS (0x80/HDMV)
  is 48/96/192 kHz only in ffmpeg; nothing else ffmpeg reads carries 44.1 kHz LPCM in TS.
  Chosen: **no resampling**. 32/44.1 kHz audio goes out as 302M with its true PTS; the true
  rate is in the PMT (`PMAI` descriptor, version change on a rate change) and in `status`
  (`aud_hz`). A stock ffmpeg decodes it bit-exact but labelled 48000 Hz; relabelling without
  resampling restores it: `ffmpeg -i rec.ts -af asetrate=44100 -c:a flac out.flac` gives a
  44100 Hz FLAC whose samples are identical (checked: same md5 of the s32le decode).
  `mirrorctl` (F4) must do this from the PMAI descriptor. **For the user to confirm.**
- **PCR source:** the PL's 90 kHz PTS clock. PCR = packet time − `delay_ms` (default 100 ms),
  packet *k* at t0 + k·1504/ts_rate; so the PCR follows the byte position exactly at the
  constant rate (≤ 1 tick from the extension-0 rounding) and shares the PTS time base. The PL
  has no "current PTS" register: for the PL source pump locks the ARM timer to the blocks'
  PTS (each block is seen just after its end; the offset follows the largest lower bound,
  leaking 1 tick/s for crystal drift) and starts the mux after the first block (or 200 ms).
  F1 could add a PTS-now register to make this exact; not needed for audio.
- **rtx window sizing:** 49152 slots of 1344 B (63 MB of DDR, below the audio ring at
  0x0A000000), minus a guard of 1024 for frames still in the GEM queue: 48128 datagrams =
  2.1 s at 240 Mb/s of TS (mode A's maximum), 0.56 s at 900 Mb/s, 127 s at the 4 Mb/s
  audio-only default. Mode B near line rate may want more slots (Phase 8).
- **Synthetic source by default** (`source=synth`): `source=pl` is used only on request and
  after checking PL configured + level shifters, since a GP0 read of a design without the
  engine hangs the CPU.

### Host test results (`make pump-test`)
- Unit tests: 366 checks, 0 failures — TS/PAT/PMT/PCR/PTS/PES/302M bytes equal to an
  independent Python model (`ts_model.py`, bit-string implementation from the specs),
  including split (wrapped) blocks, every V/U/C/parity/ECC/B flag combination, and 1- and
  2-byte stuffing adaptation fields; mux scheduling (exact rational packet clock across the
  33-bit wrap), PSI/PCR rules, rate change → new PMT version first, continuity counters,
  late-block detection; rtx window/lookup across 2³² sequence wrap, NACK clipping, expiry
  while queued, queue full, token bucket; synthetic ring format, drops with the
  discontinuity flag, ring wrap inside a block; control `set`/`start`/`nack` parsing.
- The model's 302M packing equals **ffmpeg's s302m encoder** output byte for byte (4800
  frames).
- pumphost TS files, checked by `check_ts.py --ffmpeg` (ffmpeg 7.1.6): 48 kHz 10 s at
  4 Mb/s, 44.1 kHz 5 s at 20 Mb/s across the 33-bit PTS wrap, 32 kHz 5 s at 3.5 Mb/s:
  ffprobe `s302m, 2 ch, 24 bit`; **ffmpeg's decode bit-exact against the synthetic PCM**;
  PCR max interval 22-23 ms; PCR vs the constant rate ≤ 0.68 tick; PTS − PCR ≥ 93 ms (31 ms
  with delay 40 ms); no CC errors.
- UDP loopback (`loopback.sh`, pumphost + `pumpctl.py`/`udprecv.py`):
  - rtx, 4 Mb/s, 1 % of datagrams and 1 % of NACKs lost, 8 s: 35 lost, 35 recovered,
    **3041/3041 datagrams delivered (100 %)**, decode bit-exact, max recovery 2-18 ms;
  - rtx, 40 Mb/s, 44.1 kHz, 2 % lost (re-sends too), 6 s: 454 lost, all recovered (some
    after a second NACK), **22800/22800 (100 %)**, bit-exact, max recovery ≤ 86 ms;
  - ts, 1 % lost: 27 datagrams lost (27 CC errors), the remaining audio bit-exact, with gaps.
- `make pump`: warning-free (-Wall -Wextra), pump.bin 52.9 KB, image 0x04000000-0x04029800
  (BSS + MMU table + stacks included), still at 0x04000000.

### Board procedure (`tools/p5_board_test.sh`)
From the PC wired to the board (192.168.1.10/24, UDP 5004 open inbound; control replies
return as established), JTAG boot mode, no bitstream: the script builds and loads pump
(`jtag/bringup.sh pump`), logs the UART (`serialsh.py watch`), waits for `link=up`, pings,
then records with the synthetic source and checks each file with
`sw/pump/test/check_ts.py --ffmpeg` (ffprobe, ffmpeg decode, bit-exact vs the synthetic PCM)
and decodes it to a WAV for listening:
1. `ts`, 48 kHz, 4 Mb/s, 20 s; 2. `rtx`, same; 3. `rtx` with 1 % of datagrams dropped by the
receiver on purpose (NACK + zero-copy re-send on the real GEM); 4. `rtx`, 44.1 kHz, 40 Mb/s,
2 % dropped; 5. keepalive timeout (`start` alone, stopped after ~5 s).
Output: `build/p5board/summary.txt` (PASS/FAIL per step), `*.pc.log` (receiver and
board counters), `*.check.txt`, `*.wav`, `uart.log`. The Phase 5 exit needs only intact
audio on the board (user, 2026-12-11); the bit-exact check comes free with the synthetic
source.

### Open items
- Board run of the above (pending).
- 44.1/32 kHz handling (relabel in mirrorctl) to be confirmed by the user.
- PL source on the board once a bitstream with the capture engine and the HDMI audio path
  exists (`set source=pl`); the PTS clock tracking is untested on hardware.
- Phase 7: zero-copy video payload (descriptor count per datagram or PL packetizer) and the
  rtx index for it; PCR possibly moved to the video PID.

## F2/F3 on the board: synthetic audio over GbE (2026-12-11, run by the orchestrator)

Fresh power-up, `tools/p5_board_test.sh` from the dev VM (pump e0dadb0 + local
build `dd87e5b-dirty`, synthetic source, direct cable to `ens7`). All six steps
PASS; logs in [data/p5-board-synth/](data/p5-board-synth/).

| Run | Format | Rate | TS rate | Loss injected by the receiver | Delivered | Decode vs synthetic PCM |
|---|---|---|---|---|---|---|
| ts48 | ts | 48 kHz | 4 Mb/s | none | 7600 dgrams, CC errors 0 | 959808 samples BIT-EXACT (ffmpeg s302m) |
| rtx48 | rtx | 48 kHz | 4 Mb/s | none | 7601/7601 | BIT-EXACT |
| rtx48_drop1 | rtx | 48 kHz | 4 Mb/s | 1 % (83 dgrams) | **7601/7601**, 82 NACKs, 83 re-sent, max recovery 45 ms, unrecovered 0 | 960000 samples BIT-EXACT |
| rtx44_drop2 | rtx | 44.1 kHz | 40 Mb/s | 2 % | 37997 sent, 817 NACKs, 838 re-sent, unrecovered 0 | 440832 samples BIT-EXACT |
| keepalive | ts | 48 kHz | 4 Mb/s | keepalives stopped | stream stopped by itself after 7 s ("keepalive timeout") | n/a |

Board counters: `aud_late 0`, `aud_skipped 0`, `aud_seq_gaps 0`, `tx_fail 0`,
`expired 0`, PCRs every ~20 ms. Retransmission on the real GEM works.

## F4: `mirrorctl` v1 (2026-12-11)

Written and host-tested; **not yet run against the board or on the recording PC**.

### What was built
`mirrorctl/` (Rust 2021, std only, no crates, `Cargo.lock` committed; builds offline with
`cargo build --release`; Debian's rustc/cargo 1.85.1 pinned in `pynq/debs.txt`). Release
binary 655 KB (x86-64, stripped, LTO).
- Commands: `status [--json]`, `set k=v ...`, `start [--format ts|rtx] [--port N]` (keepalive
  every 1 s, Ctrl-C → `stop`), `stop`, `send TEXT`, `record OUT.mkv [--format rtx|ts]
  [--seconds N] [--ts OUT.ts] [--set k=v] [--audio-rate HZ] ...`. Global `--board`,
  `--port` (control; after `start`/`record` it is the stream port), `--stream-port`, `--bind`,
  `--timeout`, `--retries`.
- Modules: `proto` (request formatting, reply parsing/matching, JSON), `ctl` (UDP client,
  retries, skips stray keepalive/nack replies), `rtx` (pure receiver state machine:
  reorder buffer, gap → immediate NACK, re-NACK every 40 ms, give up after 1.5 s or on an
  unambiguous `expired=` reply, 2^32 wrap, first datagrams < 64 NACKed from 0, jumps
  > 65536 given up; stats received/lost/recovered/unrecovered/duplicate/late), `ts`
  (PAT → PMT → `PMAI` rate, CC check), `ffmpeg` (child with its own process group, fed by a
  writer thread), `record`, `sys` (SIGINT/console handler, `SO_RCVBUF` via FFI), `cli`.
- `record`: binds the stream port before `start`; holds the TS until the PMT's PMAI gives
  the rate (fallback after 2 s: `status` `aud_hz`, else `synth_fs` for the synthetic source,
  else 48 kHz); ffmpeg `-f mpegts -i pipe:0 -map 0:v? -map 0:a -c:v copy [-af
  asetrate=R,asetpts=PTS*R/48000] -c:a flac -f matroska OUT.mkv`; a rate change mid-stream
  starts `OUT-2.mkv` at the PMT packet (last PAT prepended). Ends on `--seconds`, Ctrl-C,
  3 s idle, or the board's `err idle`; rtx drains outstanding re-sends (≤ give-up + 0.5 s)
  before `stop`. Exit 0 / 1 error / 2 usage / 3 written with unrecovered rtx datagrams.
- **Finding (ffmpeg 7.1):** `asetrate` alone also stretches the timestamps by 48000/R (a
  5.0 s 44.1 kHz recording had 5.436 s of timestamps, FLAC frames 104 ms long at 114 ms
  steps). `asetpts=PTS*R/48000` undoes it and keeps the board's PTS, gaps included (checked
  on a TS with 60 datagrams cut: duration stays 2.995 s; `N/SR/TB` would shorten it to
  2.834 s). docs/protocol.md's hint `-af asetrate=44100` alone has this problem.
- NACK requests are kept ≤ 256 bytes as well as ≤ 16 ranges (`udprecv.py` only limits the
  ranges; with 10-digit sequence numbers 16 ranges can exceed 256 bytes, after ~12 h at
  240 Mb/s).

### Tests
- `cargo test`: 27 unit tests: protocol examples from docs/protocol.md (start forms,
  `nack 1041 1`, reply parsing, status → JSON), NACK request limits and the 2^32 wrap, rtx
  receiver (wire example, retry/give-up/late, `expired`, stream id + restart, huge jump, wrap,
  simulated 2-5 % loss + 20 % NACK loss + duplication + reordering → every datagram once,
  in order), PMT/PMAI parser on the board's PMT bytes (pumphost fixture) + CRC errors,
  segment split at a rate change, ffmpeg arguments, CLI.
- `mirrorctl/tests/loopback.sh` (pumphost on 127.0.0.1, loss of first sends + re-sends and
  of NACKs injected by pumphost; each TS checked by `check_ts.py --ffmpeg`, each MKV by
  `mirrorctl/tests/check_mkv.py`: FLAC / 2 ch / rate / 24 bit, decoded PCM = the TS's
  decode, duration = samples / rate):

| Case | Format, rate | Loss (dgrams / NACKs) | Result |
|---|---|---|---|
| rtx48 | rtx, 48 kHz, 4 Mb/s, 8 s | 2 % / 1 % | 55 lost, 55 recovered, 3042/3042; MKV 384000 samples BIT-EXACT |
| rtx44 | rtx, 44.1 kHz, 40 Mb/s, 6 s | 2 % / 1 % | 466 lost, all recovered (max 84 ms), 22792/22792; MKV 44100 Hz, BIT-EXACT |
| rtx32 | rtx, 32 kHz, 4 Mb/s, 5 s | 1 % / 1 % | 13/13 recovered; MKV 32000 Hz, BIT-EXACT |
| ts48 | ts, 48 kHz, 4 Mb/s, 5 s | none | CC errors 0; BIT-EXACT |
| ts44 | ts, 44.1 kHz, 20 Mb/s, 5 s | none | CC errors 0; MKV 44100 Hz, BIT-EXACT |
| rtx48int | rtx, 48 kHz, SIGINT after 4 s | 2 % / 1 % | clean stop, 1519/1519, valid MKV, BIT-EXACT |

  Also by hand: rtx at 240 Mb/s of TS, 1 % loss, 5 s: 1140 lost, all recovered (max 49 ms),
  113966/113966, MKV bit-exact; error paths (board unreachable, no stream within `--wait`
  → firewall hint, unwritable output, `err bad-key`).

### Open items
- Run on the recording PC against the board (`mirrorctl record rec.mkv --seconds 20`, then
  `--set synth_fs=44100`); Windows build not compiled here (the FFI for Ctrl-C and
  `SO_RCVBUF` is written for it).
- A lost `start` reply makes the retry restart the stream (new stream id); the rtx
  receiver switches to a new id once the old one has been silent for 300 ms (unit-tested,
  not exercised on the wire).
- `--bind` takes an address, not an interface name.
