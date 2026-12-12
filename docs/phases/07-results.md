# Phase 7 results

## mirrorctl

The PC side of mode A: `mirrorctl record --video copy|x265`, `--later`, `transcode`,
`view` and `record --view` (`mirrorctl/README.md`). **Tested on the VM with synthetic TS,
not with the board.**

### What it does
- **Copy (default):** the board's H.264 goes into the MKV unchanged, with the FLAC audio.
  - The file starts at the first access unit that has the random-access indicator (or an
    IDR slice) and an SPS. The last PAT/PMT are put in front, and the audio starts at its
    next PES.
  - At an audio rate change, the new file keeps all its audio and drops video until the
    next IDR.
  - Timestamps are the TS PTS, so A/V sync is the board's.
- **Colour tags:** mirrorctl parses the SPS VUI itself (`src/h264.rs`). It tags the MKV
  with the range (full unless the VUI says limited) and the primaries/transfer/matrix
  (BT.709 unless the VUI says otherwise).
  - ffmpeg 7.1 honours `-color_range` etc. with `-c:v copy`.
  - With x265, the same values reach the HEVC VUI through ffmpeg's libx265 wrapper.
- **End of a recording:** a video PES has PES_packet_length 0, so `PesTail` holds the
  frame in progress until the next one starts. The last, possibly cut, frame is dropped.
  - `PesTail` now keeps an offset instead of copying the held buffer per datagram, which
    would have been O(frame size) per datagram at 240 Mb/s.
- **x265:** `--crf` (default 18) or `--bitrate`, plus `--preset` and `--x265-params`.
  - **Automatic switch to copy** (user decision, 2026-12-11). The trigger is x265
    `--switch-backlog-mb` behind (default 64 MB, ~2 s at 240 Mb/s). The video PES starts
    are checked as they are fed, and the split comes at the next IDR (≤ 10 frames).
    - Before the IDR: x265, in `OUT.part1.mkv`. ffmpeg finishes in the background and the
      file is renamed at the end.
    - From the IDR: copy, in `OUT.part2.src.mkv`, starting with the last PAT/PMT. Audio
      PESs in progress finish in part 1, so no sample is lost or doubled.
    - mirrorctl then writes `OUT.join.sh`/`.cmd`: `mirrorctl transcode` of part 2 with the
      same x265 settings, then the new `mirrorctl join A B OUT --gap-90k N`.
    - The join uses the ffmpeg concat demuxer with a `duration` for part 1, so that part
      2's first frame lands N/90000 s after part 1's first frame. N is the board's PTS
      gap, measured by mirrorctl. Each file's own start offset is probed. Streams are
      copied and the colour tags kept.
    - x265 always gets `repeat-headers=1` so that the two HEVC parts concatenate.
    - No switching back to x265 once the queue drains: that needs a third part and a
      longer join chain, so it was skipped.
    - `--max-backlog-mb` (2048) now applies to the file being written, so it is reached
      only if even copy can't keep up.
  - **`--later`** stays as the up-front choice: it records a copy to `OUT.src.mkv` and
    writes `OUT.transcode.sh`/`.cmd` (`mirrorctl transcode`; ffprobe's colour tags; audio
    copied).
- **View:** pipes the received TS into mpv, or into ffplay if mpv is missing
  (`--player` overrides), with low-latency options and 32/44.1 kHz relabelled.
  - The player has its own queue: past 32 MB, data for it is dropped, so it never holds
    up a recording.
- **Exit status 3** now also covers continuity-counter errors. The summary lists them per
  PID.

### Tests (dev VM: ffmpeg 7.1.6 with libx264/libx265, Debian 13)
- `cargo test`: 43 unit tests, all pass. They cover:
  - the SPS parser on x264 SPSs (full range; limited 1080p with cropping; no
    video_signal_type);
  - the IDR gate (start mid-GOP, IDR found without RAI, the later-file video-only mode,
    audio-only passthrough);
  - `PesTail` with unbounded video PES, and its compaction;
  - the ffmpeg, x265, transcode and player arguments.
- `mirrorctl/tests/loopback_video.sh`: **PASS**.
  - The sources are synthetic mode-A TS from ffmpeg: testsrc2 H.264 Baseline with IDR
    every 10 frames, repeat SPS/PPS, RAI, BT.709; PID 0x100. Audio is a seeded noise
    source as 24-bit SMPTE 302M on PID 0x101.
  - `tests/fakeboard.py` speaks the control protocol and streams `ts`/`rtx` with NACKs.

  | Case | Result |
  |---|---|
  | copy, `ts`, joined mid-GOP | starts at the next IDR (7 frames skipped); 69 frames bit-exact (NAL units and decoded MD5s); audio sample-exact; A/V offset equal (−16.0 ms both) |
  | copy, 1920x1080, `rtx`, 12 datagrams dropped | 12 recovered; bit-exact; sample-exact |
  | copy, limited-range source | Matroska Range = 1 (limited), BT.709 1/1/1 |
  | x265 `--crf 28 --preset ultrafast` | HEVC VUI pc/bt709; Range = 2; PSNR 41.2 dB, luma slope 0.999 against the source (no level conversion) |
  | the checker on a deliberately squeezed x265 file | FAIL as intended (slope 0.858, 28.2 dB) |
  | x265 `--bitrate 2M --later` | copy bit-exact, script written; running it gives HEVC pc/bt709, 49.9 dB |
  | `record --view` / `view` (stand-in player) | the player got the whole TS (h264 + s302m); the recording stayed bit-exact |
  | broken: one video TS packet removed | `CC errors 1 (PID 0x0100: 1)`, exit 3; `check_video.py` FAILs (not bit-exact, frame MD5s differ) |
  | automatic switch, forced after 25 frames (test-only `--test-switch-after-frames`) | switched at the IDR of frame 30; part 2 a bit-exact copy from frame 30; after `OUT.join.sh`: 89/89 frames, each matching its own source frame better than the neighbouring ones (worst 39.4 dB at `--crf 24`), PTS continuous (0–2.933 s, 33.3 ms steps), audio sample-exact (144000 samples), tags pc/BT.709 in the container and the HEVC VUI |
  | the same, split at a P frame on purpose (`--test-split-anywhere`) | FAIL as intended: 85 of 89 frames (part 2's leading P frames can't be decoded), 59 frames off from frame 26 |
- `mirrorctl/tests/loopback.sh` (audio, pumphost): **PASS**, all six cases.
  - It was run against the committed `sw/pump` (HEAD). The working tree's in-progress
    pump video changes did not link in that script at the time (`h264_aud` is missing from
    its source list).

### Not tested here (recording PC, with the board)
- mpv: it is not installed on the VM, so the mpv arguments are untested. ffplay was
  started headless (SDL dummy) and ran.
- Real-time x265 speed at 1080p30. The automatic switch was triggered only by the test
  option, never by a real backlog.
- 240 Mb/s through the whole chain, and A/V sync over an hour (Phase 7 exit criteria).

## PS side (pump): SPS/PPS, rate control, H.264 in the TS, encoder HAL

**Host-tested, not on the board** (there is no encoder bitstream yet). Code in `sw/pump`
(`h264hdr.c`, `rc.c`, `venc.c`, `venc_pl.c`, `mux.c`, `ts.c`, `ctrl.c`, `tsnet.c`), the
draft PL ↔ PS contract in [docs/encoder-interface.md](../encoder-interface.md) (DRAFT),
wire format in [docs/protocol.md](../protocol.md). `make pump-test` runs everything below.

### Tests (`make pump-test`, all pass)
- `host_test`: 461 checks, among them:
  - SPS+PPS from `h264hdr.c` = `sim/hardh264/h264hdr.py` byte for byte for 10 cases
    (1920×1080 full/limited, without colour description, 1280×720, 640×360, 320×180,
    1366×768, 176×144, 16×16, 1920×2032), AUD for IDR and P. (No size up to 1920×1088
    triggers emulation prevention in the SPS: searched all even sizes.)
  - Video PMT and the TS packets of 7 access units (2 IDRs, two of them split across the
    ring end, last-packet stuffing of 1 and 2 bytes, one-packet AUs) = `ts_model.py`'s
    independent model byte for byte; RAI on the IDRs only; an AU in time is not late.
  - VBR: null packets left out (5090 dropped vs 1269 sent at 4 Mb/s without content; none
    while video waits).
  - Rate control on a synthetic encoder (bits = k·2^(−QP/5), IDR 3×P): CBR within 3 % of
    the target with 1 and 2 frames in flight, QP within a 3-QP band, no overflow; floor
    (padding at `qp_min`); `qp_max`; the frame cap holds IDRs of 12×P content to 4×
    budget; all-intra; VBR; the scene-cut guard. Q8 log2/exp2 within 1/256 and 0.2 %.
  - `venc` on a scripted HAL: first QP with forced IDR, a QP per index entry, wrapped AU
    spans, SPS/PPS on IDRs only, aborted frame skipped and its bytes released in order.
  - Control port: the new keys, their errors, all-or-nothing `set`, `qp_min > qp_max`.
- TS files through `check_ts.py` (new video checks: PMT, AUD first, SPS/PPS before IDR
  slices, RAI on IDR AUs only, PTS strictly increasing, each AU complete before its PTS on
  the PCR time line, ffmpeg decode silent and equal to per-frame MD5s):
  - the Verilator core's 320×192 stream (`test/data/core_320x192_q32.264`, 40 frames,
    crowd_run then old_town, IDR 10; 128 KB) muxed by `pumphost` at 2 Mb/s, CBR and VBR
    (limited range, across the 33-bit PTS wrap): ffprobe *h264 Constrained Baseline
    320x180 level 51, range pc (tv), bt709/bt709/bt709*; **the decode equals the core's
    reconstruction (cropped) for all 148 frames**; audio bit-exact as before;
  - once, by hand: 10 frames of 1080p old_town from the Verilator core (QP 24, IDR 5) at
    240 Mb/s: *1920x1080*, 88 AUs decoded = the core's reconstruction, BIT-EXACT; PTS − PCR
    at an AU's end ≥ 429 ms.
- UDP loopback (`test/loopback.sh`): new case mode A over `rtx` with 1 % datagrams and 1 %
  NACKs lost: 3157/3157 delivered, 178 frames decoded bit-exact.
- `mirrorctl/tests/loopback.sh` (its pumphost source list now has `h264hdr.c rc.c
  venc.c`): PASS.
- Broken variants fail as they should: level_idc − 1 in `h264hdr.c` → 10 SPS vector
  failures; RAI flag cleared in `mux.c` → the TS vector and the RAI count fail in
  `host_test`, `check_ts.py` reports "random_access_indicator not set" on every IDR; SPS/PPS
  left out in `venc.c` → `check_ts.py` "no SPS/PPS before the slice".

### Rate control on the 1080p bit-count trace
Trace: frame sizes of the Verilator core at 1080p from the Phase 6b evaluation runs
(`build/h264/eval6b/*.jsonl`: QP 4/12/20/26/32/38, IDR-10 and all-intra), interpolated
per clip over QP 0–51 (`test/rc_trace.py` → `test/data/rc_trace_1080p.txt`). Closed loop
in `pumphost --trace`: a model of the PL encoder (frame captured, encoded in 80 % of a
frame period, QP latched at the start, so the QP decision for frame n+2 is made while
n+1 encodes), the real `venc`/`rc`/mux/audio. Scenario: crowd_run 10 s, static 5 s,
old_town 10 s, minecraft 10 s, graphics 5 s, crowd_run 5 s, 30 fps, `delay_ms=auto`
(500 ms: 400 ms buffer). Limits of the model: a P frame's size ignores its reference's QP,
the clips repeat 9 P frames.

Video rate per 1 s window, in % of `bitrate`, for the segments where the content can fill
the budget (the others sit at `qp_min` or the scene-cut guard and are padded, as specified):

| bitrate, mode | crowd_run | old_town | minecraft | crowd_run (after graphics) | QP range | largest IDR / budget | late AUs |
|---|---|---|---|---|---|---|---|
| 240 M CBR IDR 10 | 99.5–101.0 | 99.2–103.3 | padded (QP 10: 81 %) | 97.1–100.7 | 10–49 | 1.4 | 0 |
| 240 M CBR IDR 1 | 99.9–100.2 | 99.8–100.1 | padded (85 %) | 96.6–100.2 | 10–18 | 1.5 | 0 |
| 100 M CBR | 99.6–100.8 | 94.1–101.5 | 98.9–101.7 | 97.0–100.4 | 10–51 | 3.5 | 0 |
| 50 M CBR | 99.6–100.6 | 88.2–101.8 (guard) | 99.1–101.9 | 96.5–100.3 | 10–51 | 6.9 | 0 |
| 50 M CBR IDR 1 | 99.8–100.1 | 99.5–100.4 | 99.8–100.2 | 96.8–100.1 | 10–51 | 6.9 | 0 |
| 50 M CBR IDR 30 | 99.5–100.8 | 86.4–101.1 (guard) | 99.0–101.3 | 96.4–100.0 | 10–51 | 6.9 | 0 |
| 50 M VBR | 99.4–100.8 | 98.7–110.5 | 98.0–102.1 | 97.4–100.1 | 10–51 | 6.9 | 0 |
| 20 M CBR | 99.2–100.9 | 82–96 (guard) | 98.9–102.0 | 97.2–101.3 | 23–51 | 6.5 | 0 |
| 20 M CBR, delay 1000 ms | 99.2–101.1 | 98.1–102.4 | 98.8–101.8 | 97.4–100.8 | 10–51 | 17.3 | 0 |
| 8 M CBR | 99.5–100.7 | 38–49 (guard) | 98.8–101.1 | 97.0–100.7 | 39–51 | 3.2 | 0 |

- **CBR holds the target within ±1 % per second (±3.5 % in the worst window) on content
  that can fill it**, segment means 99.2–100.3 %; the first window after a cut from easy
  content is lower (the QP comes down at ≤ 4 per frame). No buffer overflow, no late AU,
  no input drop in any run. The TS itself is exactly `ts_rate_used` by construction.
- At 240 Mb/s minecraft/static/graphics cannot spend the budget even at QP 10 (`qp_min`):
  padded, as PLAN.md §3 says; the whole 45 s run averages 75 % of 240 Mb/s.
- **Frame cap:** IDRs stay ≤ 4× the budget except the first frames after a scene cut
  from easy to hard content (up to 6.9× here; 17× when the scene-cut guard is relaxed by a
  long delay): the model cannot see a cut coming, the frame in flight and the IDR are
  already coded at the easy content's QP.
- **Scene-cut guard** (keeps those frames in time): it never binds at 240/100 Mb/s; at
  ≤ 50 Mb/s it holds easy content at the QP where a worst-case frame fits the buffer, and
  its prior is pessimistic for old_town (grainy but cheaper than the prior): 82–96 % at
  20 Mb/s, 38–49 % at 8 Mb/s. `delay_ms=1000` removes the effect (and the late-AU risk is
  still 0 in this run). Tuning option for later: learn the prior from the content seen.
- VBR: same steady state, with the buffer allowed to fill to 3/4 (windows up to 110 %
  after a cut), and on the wire 234446 null packets left out of 237351 (the TS rate
  follows the content).

### Decisions (implementation level)
- `bitrate` is the **video elementary-stream rate** (1–240 Mb/s, the Level 5.1 MaxBR
  quantity); the TS rate is derived (`bitrate` × (1 + 1/46 + 1/100) + 72 kb/s + 3.4 Mb/s for
  audio/PSI/PCR = 251.1 Mb/s at 240 Mb/s), so 1 Mb/s video still carries the 3 Mb/s audio.
- **PCR stays on the audio PID 0x101** in mode A (one rule for both modes, spacing
  independent of video bursts, PCR-only fallback). Max PCR interval measured 23 ms.
- **PTS only** in video PES headers (DTS = PTS, left out as ffmpeg does); unbounded PES;
  an **AUD in every access unit** (ISO/IEC 13818-1 2.14 requires it); RAI in the first
  packet of IDR AUs; 0–3 PES stuffing bytes keep the slice bytes word-aligned for the copy.
- `delay_ms=auto` (new default): 100 ms audio only, **500 ms mode A** (rate-control buffer
  = delay − 100 ms capture/encode latency = 400 ms).
- `mode` default stays `audio` until the encoder bitstream exists; mode A requires
  `source=pl` (the mux clock is the PL's PTS counter).
- Capped VBR = the same controller with a higher fill target plus null packets left out on
  the wire (a datagram spans ≤ 10 ms of packet time); `qp_min` is the quality target.
- Rate control: QP ±4 per frame, frame cap 4× budget, frames in flight projected,
  scene-cut guard (3600 bits/MB at QP 0, /2 per 12 QP), IDR surprises read as content.
- Encoder interface (DRAFT): the IDR cadence, `frame_num`, `idr_pic_id` and QP latching in
  the PL; the PS writes NEXT (QP, force IDR); NAL writer back-pressures instead of
  dropping; index entry with offset, length, PTS, type, QP, status words.

### Zero-copy (Phase 5 → 7 open item): recommendation (b) CPU copy — needs the user
240 Mb/s of video is 30 MB/s of NAL bytes, ~23.9 k datagrams/s of 1316 B at 251 Mb/s TS.

- **(a) More GEM descriptors:** each datagram = UDP header + 7 × (CPU-built 4–30-byte TS/PES
  header + 0–184-byte payload from the ring) = up to 15 descriptors (`GEM_MAX_SEG` 6 today):
  357 k descriptors/s, 4-byte header fetches, byte-aligned payload buffers (the GEM must
  accept them: to verify on the board); the TX ring (512) would hold 34 datagrams = 1.4 ms,
  so ≥ 2048; the rtx window must keep the payloads, so the NAL ring must hold 2.1 s
  (64 MB at 240 Mb/s) and its release follows the rtx window; slots become header + segment
  lists; `tss`/`rtx`/`gem`/`mux` all change. Not small, and the GEM behaviour is untested.
- **(b) CPU copies the NAL bytes into the slots** (implemented: the mux does this today,
  also the only way the host tests can run): the CPU already writes and cleans every slot
  byte (31 MB/s at 251 Mb/s, null packets included), so the extra cost is reading 30 MB/s
  from DDR after invalidating it. Estimate for the 650 MHz A9 (no board measurement yet):
  word copy from L1 ~800 MB/s, from DDR without prefetch ~32 B per ~120 ns line fill ≈
  250 MB/s, with write-allocate on the destination ~150 MB/s → **~20 % of the CPU** at
  30 MB/s, plus ~1 M line invalidations/s (~5–8 %): **~10–30 % in total**, leaving ample
  headroom (the CPU does little else). It keeps 2 descriptors per datagram, the rtx window
  in the slots (re-sends stay zero-copy), and a small NAL ring (16 MiB). The UART command
  **`copybw`** measures exactly this on the board (invalidate, 184-byte pieces into TS
  slots, clean) and prints the CPU share at 30 MB/s; run it at the first board bring-up.
- **(c) PL TS packetizer:** PES/TS headers, CC, RAI, stuffing, SPS/PPS insertion (bytes
  from the PS) in RTL; LUTs and timing where the core already takes most of the fabric,
  and the audio/PSI/PCR scheduling split between PL and PS. Not recommended.

**This touches PLAN.md:** §6 says the GEM DMA reads payloads straight from the DDR rings
the PL wrote, and §3 (pipeline 6) says zero-copy scatter-gather. (b) makes the video path
copy compressed bytes (never pixels, so CLAUDE.md's hard constraint holds). PLAN.md is not
changed here; the choice is the user's. If (b) is not acceptable, (a) is the
PLAN-conforming fallback; the mux's single copy point (`video_packet` in `mux.c`) is where
it would hook in.

### Open questions
- Zero-copy (above): accept (b) and update PLAN.md §3/§6 wording, or require (a).
- The encoder interface is a draft for the PL task (HP port, where the sequencer lives,
  error flags). With no audio at all, mode A needs a PTS clock lock from the encoder's
  PTS registers (pump locks to audio blocks today).
- Scene-cut guard prior at low bitrates (old_town 82–96 % at 20 Mb/s with the default
  delay); `qp_min` default 10 (at 240 Mb/s easy content pads at QP 10).

## Area: combined design (closure plan step 4)

`rtl/top/mode_a_draft_top.v`: everything `hdmi_capture_top` has (passthrough,
audio, EDID proxy, PS7 capture), unchanged, plus `h264_core` (rtl/h264 at
`b610d7d`) driven like `h264_core_timing_top.v` (LFSR inputs, outputs
XOR-reduced to two PMOD pins) on its own clock: a third MMCM from sysclk,
71.67 MHz, reset synchroniser on its lock. For area only: synth
(`synth_xilinx -flatten -abc9`) and nextpnr `--pack-only`, no placement.
Rerun: `rtl/top/area.sh` (rtl/top/README.md).

nextpnr variants: `.orig` = openXC7 12b4fb4; fork = `dce200b` (T2 carry DI
bypass + T1 position count, vendor/nextpnr.md); `fit` = fork with
`-o carry-di-bypass=fit`. Device xc7z020: 53,200 LUT positions.

| | `.orig` | fork | fork, `fit` |
|---|---|---|---|
| SLICE_LUTX cells (utilisation line) | 64,737 (121 %) | 49,968 (93 %) | 62,445 (117 %) |
| T1 lower bound on LUT positions | (not reported) | 28,199 (53 %): 6,429 whole + 43,539 pairable | 34,437 (64 %): 6,429 whole + 56,016 pairable |
| `lut_sites.py` upper bound | 47,944 (90.1 %) | 46,719 (87.8 %) | 46,719 (87.8 %) |
| Carry DIs on the bypass pin | 0 | 13,544 | 1,067 |
| FF | 34,839 (33 %) | same | same |
| CARRY4 | 4,008 (30 %) | same | same |
| BRAM | 58 RAMB36 + 6 RAMB18 = 61 of 140 (44 %) | same | same |
| DSP48E1 | 25 of 220 (11 %) | same | same |
| MMCME2_ADV | 3 of 4 | same | same |
| BUFGCTRL | 9 of 32 | same | same |

- `fit` keeps the DI feed-throughs as LUT cells in the 5LUT of the carry's
  own position: more cells, the same number of positions.
- The lower bound is loose: most LUT2–5 count as pairable, but a pair must
  read ≤ 5 distinct nets. On the core alone the bound is 36 % against ~60 %
  placed (run 2: 32,214 positions, upper bound then 34,491).
  `lut_sites.py`'s upper bound has tracked placement closely (93 % of it in
  run 2), so the combined design should place at **~80–88 % of the LUT
  positions**.

Where the area goes (fork binary, upper bound):

| | SLICE_LUTX cells | LUT positions (upper bound) | FF | CARRY4 | BRAM36 eq. | DSP |
|---|---|---|---|---|---|---|
| `hdmi_capture_top` alone | 14,439 (`.orig`: 17,553) | 13,774 (25.9 %) | 12,907 | 1,003 | 4.5 | 0 |
| core + harness (difference) | ~35,500 | ~32,900 (~62 %) | ~21,900 | 3,005 | 56.5 | 25 |
| combined | 49,968 | 46,719 (87.8 %) | 34,839 | 4,008 | 61 | 25 |

The core (run 4 netlist alone: 34,936 cells, upper bound 32,388) is about
70 % of the LUT area. Neither half was changed for this measurement.

Notes:
- With `.orig` (and the fork before T1) nextpnr does **not** refuse this
  design: on an xc7z020, which has the whole die, `check_part_limits` had
  no LUT check at all (`part_limits` is set only for parts on a bigger die).
  The 121 % was the utilisation line only. Since `dce200b` the check runs
  on every part, on the lower bound.
- The two sysclk MMCMs (`msys` and the core's `mcore`) share the sysclk
  pin; the packer put them at X178Y147 and X178Y43. Not checked through
  placement.
