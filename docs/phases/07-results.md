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

**Capture-side cuts (implemented, docs/phases/07-capture-area.md §6):** `DEBUG=0` in the
draft top (no JTAG status/statistics/Gate A), eye map in LUT-RAM, `msys` makes the core's
71.67 MHz (MMCM 3 → 2, BUFG 9 → 7). Same core (b610d7d), fork pack-only: **46,719 →
40,386 positions (87.8 → 75.9 %)**, T1 28,199 → 24,674, FF 34,839 → 27,438, CARRY4
4,008 → 3,664, BRAM unchanged. Capture design alone 13,774 → 7,733.

## Carry chains (closure plan step 4)

Goal: fewer LUT positions taken by carry chains, without changing function.
Netlists:
- the combined mode A netlist `build/mode_a_draft/top.json` (rtl/h264
  `b610d7d` + capture HEAD);
- for the core alone, `build/handoff/run4/inputs/top.json`.

Tools are in `rtl/h264/eval/carry/` (README); outputs are in `build/carry/`.

### Where the carry chains come from

`carry_map.py` on the yosys netlist finds 3,818 CARRY4s in 1,382 chains, which
is 15,272 positions. nextpnr makes 4,008 CARRY4s of them; the extra ones come
from feed-out positions and from chains split at a mid-chain CO.

| positions | count | |
|---|---:|---|
| live | 13,405 | an O or CO is read, here or higher up the chain |
| **dead** | **1,867** | above the last read output; 1,805 of them have S = DI = 0, from yosys padding every `$alu` to a multiple of 4 |
| live S: real logic (LUT2–6) | 8,722 | |
| live S: from a flip-flop | 3,064 | operand bit constant: counters, `x + k` |
| live S: constant | 501 | mostly the top bit of `{0,a} + {0,b}`, i.e. O = the carry-out |
| live S: inverter / other chain / DSP | 792 / 218 / 109 | |
| feed-out positions added by nextpnr | 60 | a compare's CO leaves through a `$feed$zero` XORCY; 57 of them add a whole CARRY4 |

Before this work, nextpnr gave every dead position a GND feed-through LUT1 on
S. Those 1,867 positions are about a quarter of the 6,878 "LUT1 on S" cells.

By domain and kind (positions, incl. dead and feed-out). `k` means one
operand is constant. maccmap chains (multi-operand sums, no `src`) are named
after a net they drive.

| | chains | positions | dead |
|---|---:|---:|---:|
| core add | 834 | 9,728 | 1,293 |
| core addk / cmp | 165 / 39 | 1,332 / 223 | 247 |
| capture addk (counters) | 194 | 2,309 | 150 |
| capture add / cmp | 92 | 1,048 | 84 |
| unattributed maccmap | 58 | 692 | 93 |

Top files:

| file | positions |
|---|---:|
| `s1_sad64.v` (×2 instances, `u_s1.u_sad`, `u_psad`) | 2,816 (+384 maccmap) |
| `s2_inv.v` | 1,328 |
| `s1_intra.v` | 1,003 |
| `s2_ipred.v` | 948 |
| `cap_audio.v` | 680 |
| `s2_fwd.v` | 680 |
| `p_me.v` | 500 |
| `rx_lane_align.v` | 480 |

Top lines:

| line | positions | note |
|---|---:|---|
| `s1_sad64.v:46` `df = {0,a} - {0,b}` | 1,536 | 128 × 9 bits, 384 dead |
| `s1_sad64.v:47` `(df ^ {8{s}}) + s` | 1,024 | the conditional negate of \|a−b\| |
| `s2_inv.v:329` `pred + rr` | 320 | |
| `s2_fwd.v:135` | 256 | |
| `s1_intra.v:453` `pacc` | 256 | |
| `rx_lane_align.v:86` `tok + 1` | 240 | 30 × 8-bit counters |

Short chains are common: 284 chains have a live width ≤ 4, and 487 ≤ 8.

### Change 1: nextpnr `-o carry-trim=on` (fork `9935c3f`, off by default)

The packer drops the positions above the last read output of each chain. The
CARRY4 keeps its bel. The dropped S/DI pins stay unconnected, so the LUTs of
those positions are free; the O6 there still drives the unused S. The 7–12
LUTs that fed only dropped pins are removed too. No FASM change was needed.
Function is unchanged by construction: nothing reads the dropped outputs.

| `--pack-only` | fork default | `carry-trim=on` | Δ |
|---|---:|---:|---:|
| combined: `lut_sites.py` upper bound | 46,719 (87.8 %) | **44,861 (84.3 %)** | −1,858 |
| combined: T1 lower bound | 28,199 (53 %) | 27,269 (51 %) | −930 |
| combined: carry positions / CARRY4 | 15,462 / 4,008 | 13,600 / 3,986 | −1,862 / −22 |
| combined: SLICE_LUTX cells | 49,968 | 48,109 | −1,859 |
| core alone (run 4): upper bound | 32,388 (60.9 %) | 30,877 (58.0 %) | −1,511 |
| core alone: T1 lower bound | 19,643 | 18,887 | −756 |

Timing: no path changes. The dropped positions are above every read output,
and the yosys netlist is the same.

Verification:
- `rtl/h264/eval/carry_test/run.sh` with `NEXTPNR_ARGS="-o carry-trim=on"`,
  on the test design with a new `nar` unit (six 5-bit adders, 3 dead
  positions each):
  - 19 positions dropped;
  - `check_carry_di.py` OK (it now accepts unconnected S/DI on dead
    positions only);
  - bit2fasm round trip identical (carry mux features and whole frames);
  - the iverilog bench passes.
- `freed_luts.py`: 21 of the 22 unconnected positions hold other logic in
  their 6LUT and/or 5LUT after placement. The board test therefore covers
  the real case.
- **Board check pending** (user):
  `build/carry/carry_test_trim/carry_test_top.bit`. Same procedure as T2
  (docs/phases/06b-results.md step 8):
  - LD1 stays on and LD2 off;
  - holding BTN0 lights LD2;
  - BTN1 clears it.

  After it passes, make `on` the default or pass it in the P&R scripts.

### Placement: not measured

One placement-only run of the combined design was tried. It used fork
`9935c3f` with default options (carry-trim off), `--no-route --freq 71.67
--seed 1 --placer-heap-beta 0.5`, and `build/mode_a_draft/top.xdc`.
- It did **not get through HeAP's first main iteration in 45 min**: 91 % CPU,
  1.1 GB, no log line after "Running main analytical placer, max placement
  attempts per cell = 996454082".
- For comparison, run 4's first iteration on the core alone took 2–4 min.
- It was killed. The combined design is not placed again on the VM, so the
  saving above is pack-only.
- The upper bound has tracked placement within ~7 % on the core (run 2).

### Rejected: yosys mapping of small `$alu` to LUTs

`small_alu_map.v` is a techmap rule run before `synth_xilinx`'s `fine` step.
`equiv_opt -assert` passed on `small_alu_eq.v` (add, sub, signed and unsigned
compares, constants, carry-in).

Cost per module, as CARRY4 × 4 + LUT cells:

| | `rx_lane_align` | `p_recwr` | `h264_mbwriter` |
|---|---:|---:|---:|
| as is | 1,168 | 513 | 1,727 |
| const-only, ≤ 4 bits | 1,169 | – | 1,727 |
| const-only, ≤ 6 bits | 1,196 | 463 | 1,697 |
| const-only, ≤ 8 bits | 1,263 | – | – |
| any, ≤ 4 bits | – | – | 1,684 |
| any, ≤ 8 bits | 1,946 cells, 5 CARRY4 | – | – |

- abc9's LUT counters and adders cost about as many LUTs as the carry
  positions they replace.
- Once carry-trim removes the dead positions, the remaining gain is ≈ 0.
- Compares with constants already go to LUTs (`cmp2lut`): only 2 such chains
  are left.
- No full synth was run.

### Packer ideas, not implemented

- **Absorbing S logic.** Little is left to absorb. abc9 already folds the
  operand XOR into the S LUT. The remaining LUT1s on S are flip-flop outputs
  (3,064), inverters (792, which are the S LUT themselves), constants and
  other chains' outputs.
- **The free O5 half.** The slice check (`xilinx_place.cc`) already lets an
  unrelated ≤ 5-input LUT into a carry position's 5LUT when DI does not use
  it and the OUTMUX is free. The placer does this: see the carry test.
  Nothing to add.
- **CO straight out via `[A-D]OUTMUX.CY`**, instead of a `$feed$zero` position
  or an O = CO bit (S = 0).
  - It would save up to ~60 feed-out positions and 57 CARRY4s, plus ≤ 501
    top-bit positions and the chain re-roots at 130 mid-chain COs.
  - The slice check already models CO claims on the OUTMUX. But a CO shares
    that mux with the position's O, so it is only safe where O is unread.
  - That is a new routing path: it needs its own board test.
  - Estimate: 100–600 positions.

### RTL candidates (not edited: rtl/h264, rtl/hdmi and rtl/ps7 are being changed by others)

| candidate | estimated saving (positions) |
|---|---:|
| `s1_sad64.v:47` (both SAD instances): drop the `+ df[8]` adder. Feed `df ^ sign` into the `qs` adders (the XOR folds into their S LUTs) and add the 64 sign bits once, as a popcount, at the end of the SAD tree. Same result. | ~950 |
| `s1_sad64.v:46`: the 9th bit is only the borrow. With a CO-out packer it would be free; in RTL, `a < b` shares the chain anyway. | 128 |
| `rx_lane_align.v:86`: 30 × 8-bit `tok` counters (one per tap offset?). Share one counter if they always count together. | ~200 |
| `hdmi_rx_core.v:82,84`: six 32-bit error counters. 16-bit saturating counters would do. | ~96 |
| `hdmi_pkt_parse.v:84`, `hdmi_pkt_ecc.v:73`: 16-bit saturating counters. Narrower ones, if the PS reads them often enough. | ~100 |
| `p_me.v:134` clip (24 chains + 24 feed-outs) and `s2_inv.v:330` clip to 0..255: the bounds are sign/range tests, which can be written as bit tests | ~150 |
| `h264_mbwriter.v:134` `{0,a}+{0,b}+1`, 24 × 6 bits: only the carry-out is used? Check, then a compare instead | ≤ 144 |

Together with carry-trim, these would bring the upper bound to about
80–81 % of the LUT positions. That is still dense for router2, so the
capture-side area audit and core restructuring are still needed.

### Implemented (core RTL)

Bit-exact edits of the H.264 core: same streams, reconstructions and
cycles. Base = 73bb940. "Sites" is the `lut_sites.py`-style upper bound of
one module after `synth_xilinx -flatten -abc9`: live carry positions plus
logic LUTs outside the carry positions (carry-trim assumed). The tool is
`build/carry_rtl/est.py`, a scratch script, not committed. ltp is
`sim/h264/tools/r3b/synth.sh`, then abc9.

| candidate | commit | sites before → after | ltp r3b / abc9 |
|---|---|---:|---|
| `s1_sad64.v:47`, the `+ sign` chain of \|a − b\| (×2 instances) | 87f95c1 | 1,632 → 1,283 per instance (**−698**) | 7 → 8 / 7 → 8 |
| `s1_sad64.v:46`, the borrow bit | skipped | – | – |
| `s2_inv.v:329/330`, recon add and clip | ff7193d | 2,129 → 1,969 (**−160**) | 10 → 10 / 10 → 10 |
| `p_me.v:134`, candidate clip | 2426477 | 1,320 → 1,227 (**−93**) | 12 → 12 / 12 → 12 |
| `h264_mbwriter.v:134`, nC average | d2a1c6b | 1,459 → 1,377 (**−82**) | 11 → 11 / 10 → 11 (see below) |

- **SAD.** The doc plan was a popcount of the signs at the end; this
  version is close to it. With df = a − b and s its borrow:
  - stage 1 adds (df0 ^ s0) + (df1 ^ s1) + s0 per sample pair, as a 9-bit
    chain. The XOR sits in the S LUT, and s0 is the carry-in;
  - stage 2 adds the two pairs of a row quad, with s1 as the carry-in;
  - stage 3 adds the 4 left-over s3 of a group to its `gs` sum (maccmap).

  The latency stays 4 cycles. The pair adder (`s1_sad_pair`) instantiates
  LUT4 / LUT2 / CARRY4 under `SYNTHESIS`, like `p_refwin_rep`. Inferred,
  abc9 built some S LUTs from the DI XOR, which added a second LUT level.
  The +1 ltp is one CARRY4 hop (a 9-bit chain instead of the 8-bit `+ s`
  chain); each stage still has 2 LUT levels. The saving is ~700 rather than
  ~950: the pair and quad chains need their 9th / 10th (carry-out)
  positions, and the sub chain keeps its borrow position.
- **Borrow bit, skipped.** The sign has to be a signal. An 8-bit chain's
  CO needs a nextpnr feed-out position (often a whole CARRY4), or a LUT3
  ((a7 == b7) ? d7 : b7), which costs the same position. It becomes free
  only with the CO-out packer idea.
- **s2_inv.** u = pred + r was a 17-bit chain whose top 9 positions only
  passed r's high bits through. Now {c, l} = pred + r[7:0], and
  u = 256 (h + c) + l with h = r[15:8]. So u < 0 is
  `r[15] && !(c && &r[14:8])`, and u > 255 is `!r[15] && (c || |r[14:8])`.
- **p_me.** The bounds are always lo = −16 kl and hi = 16 kh. `kl` / `kh`
  are registered at MB start, and `clip16` tests v[9:4] against each
  possible k with 6-bit constant compares (LUTs). The old `clip` is kept
  as the fallback when RX or RY is not a multiple of 16 (`CLIP16`). The
  `in_area` compares (64 positions) are unchanged.
- **mbwriter.** All of s[5:1] is used, not only the carry-out, so a compare
  cannot replace the chain. Instead the availability selects move in front
  of the adder: x = av_a ? a : av_b ? b : 0, y likewise, and nC =
  (x + y + 1) >> 1. They fold into the S/DI LUTs, and the 5-bit output mux
  goes.
  - abc9's module-level ltp rose 10 → 11 on an unrelated `d_rem` cone.
  - The nC cone alone (registered inputs with a select in front) is
    4 → 4.
- Not done: `s1_intra` (`pacc`, plane), `s2_ipred` and `s2_fwd`
  (butterflies). These chains are full-width arithmetic. Narrowing them
  needs a value-range argument, so no edit is clearly bit-exact.

**Verification**
- SAD:
  - Verilator old-vs-new unit bench: 50M random vectors plus corners
    (all 0, all 255, alternating, 0x80/0x7f, near-equal), 0 mismatches.
    Injected bugs are caught.
  - yosys SAT: the primitive branch of `s1_sad_pair` equals its
    behavioural form, and 3 broken INIT/CYINIT variants fail.
  - A BMC miter of the whole SAD did not finish (adder-tree SAT) and was
    stopped.
- s2_inv: `equiv_make` / `equiv_induct` of the whole module, 1,830 $equiv
  cells proven.
- p_me: `clip16` vs `clip` for every 10-bit v and every reachable bound
  pair (1.08M cases), plus the k derivation for all 128 × 128 positions.
- ncavg: exhaustive (4,096 cases).
- cocotb (`H264_BUILD_ROOT=build/h264/cocotb_carry`): `p_me` 3/3,
  `intra` 4/4, `p_s1` 2/2, `s2_xform` 6/6, `s3` 3/3, `core` 8/8.
- Broken variants, all caught:
  - `s2_broken.py` 5/5;
  - `ipred_broken.py PM`;
  - `run_variant.py p_me BUG=1, 2`;
  - one injected bug per edited file (SAD: `p_me` and `intra` fail; s2_inv
    clip: `s2_xform` 6/6; clip16: `p_me` 3/3; ncavg: `s3` 3/3).
- Verilator (`build/h264/vl_core_carry`): `regress.py --quick --profile new
  --ab build/h264/vl_core_carry_base/tb_core` (HEAD 73bb940): **54/54**,
  with identical streams, reconstructions and FRAME lines (bytes, cycles).

**Core netlist, run 6** (`build/h264/pnr_core_r6/top.json`, `TOP=core
REV=HEAD FREQ=91 STAGE=synth`, rtl/h264 at 2426477; 251 s, 1,103 MB):

| | LUT1–6 | INV | FF | CARRY4 | carry positions live + feed-out (`carry_map.py`) |
|---|---:|---:|---:|---:|---:|
| run 5 | 27,152 | 444 | 22,430 | 2,865 | 9,974 |
| run 6 | 26,587 | 431 | 22,068 | 2,671 | 9,030 |

Pack-only (`STAGE=pack`, fork default, carry-trim off). Run 5 was packed
in `build/carry_rtl/pack_r5`.

| | run 5 | run 6 | Δ |
|---|---:|---:|---:|
| SLICE_LUTX cells | 35,223 | 34,440 | −783 |
| `lut_sites.py` upper bound | 32,596 (61.3 %) | **31,509 (59.2 %)** | **−1,087** |
| of which carry positions | 11,525 | 10,726 | −799 |

The 9-bit pair chains are padded to 12, so dead positions rise
1,524 → 1,669. With `-o carry-trim=on` the gain is therefore about 145
larger: about −1,230 by `carry_map.py`'s live counts. This was not packed.

## CP14: the combined design after the area cuts (2026-12-11/12)

Package `build/handoff/cp14.tgz` (`rtl/h264/eval/handoff/`):
- design: `mode_a_draft_top` at 7a0b3ea (core) / 70fe0fa (capture, `DEBUG=0`, eye map, one
  sysclk MMCM);
- fork binary 9935c3f with `-o carry-trim=on`, full flow per variant, `--freq 100`.

**Pack** (`build/mode_a_cp14/summary.txt`): 41,084 `SLICE_LUTX` cells, T1 lower bound
23,230, `lut_sites.py` upper bound **37,525 positions (70.5 %)**; 39,471 (74.2 %) without
carry-trim. 3,436 CARRY4, 58 RAMB36 + 3 RAMB18, 2 MMCM.

**V5 on the VM** (`--placer-heap-beta 0.45`, default router; `build/cp14_vm/cp14/out/V5/`):
- Placement completes: 15 HeAP iterations in 8,032 s, best legal wirelength 2.34M at
  iteration 10; SA 470 s. **32,752 positions occupied (61.6 %).**
- Post-placement Fmax:

  | clock | Fmax | target | |
  |---|---:|---:|---|
  | `clk_core` | 72.93 MHz | 71.67 | pass |
  | `clk_px` | 131.04 MHz | 148.5 | **fail** |
  | `clk_sys` | 112.94 MHz | 125 | **fail** |
  | `clk_rd` | 109.59 MHz | 100 | pass |
  | `tclk_g` | 374.39 MHz | 148.5 | pass |

- The `clk_px` failures are distance: the 200 worst paths have a mean start-to-end
  distance of 159 tiles and a median detour of 1.08. 473 connections fail (mean 75
  tiles). They start in `hdmi_audio.v:96` (tap pipeline), `hdmi_pkt_ecc`,
  `hdmi_pkt_parse` and `hdmi_rx_board.v:116`. The capture logic is scattered among the
  core's cells.
- Router2 (default) overused wires per iteration:

  | 1 | 2 | 3 | 4 | 5 | **6** | 7 | 8 | 10 | 12 | 14 |
  |---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
  | 86,849 | 38,259 | 21,813 | 15,782 | 13,932 | **13,898** | 14,262 | 14,771 | 16,915 | 20,640 | 24,164 |

  Stopped by the stop rule after 8 rising iterations (6.3 h in total, peak 2.0 GB).
- At the floor: LUT input pins 39 % of the overuse, SINGLE + DOUBLE 43 %, long wires
  under 6 %. It is concentrated in the 8×8 bins at grid y ≈ 64–104. Nets with the most
  overuse: `u_x.u_ldc.hcol` / `hrow`, `u_s1.u_sad.in_tag[5]`, `u_win.l4_s[2:1]`,
  `u_x.u_ldc.rnd`, `aud.a.rst_dec`, `dec.ecc.done`.

**User's host** (`build/handoff/cp14_results/`):
- **V1** (beta 0.5, `--router2-cong-mult 0.5 --router2-bb-expand-max 3`):
  - HeAP 3,664 s (best legal wirelength at iteration 4), SA 233 s; 32,669 positions
    (61.4 %).
  - Post-placement Fmax: `clk_core` **85.77 MHz** (pass), `clk_px` **144.45** (fail),
    `clk_sys` **80.75** (fail, −4.46 ns), `clk_rd` 119.73, `tclk_g` 413.22. The
    "80.26 MHz" first reported for V1 was the place-metrics figure of its worst clock,
    `clk_sys`, not the core.
  - Router iteration 1: 97,908 overused wires. It was then killed by the old 25-min
    stall rule (fixed in `run.sh`, 21e1164), so there is no bounded-router curve for
    the combined design yet.
- **P** (beta 0.45, placement only, 5,914 s): the same placement as V5 on the VM (the
  same Fmax on every clock), so the flow is deterministic across machines.
- V3 (beta 0.4) ran overnight: see "V3" below.

**P's placement** (`pnr_index.py` + `lut_density.py`; capture cells are the `b.` names):
- LUT-position occupancy per 8×8 bin: 90–100 % in the main block (grid x ≈ 48–111,
  y ≈ 0–103) and in the bottom rows (y ≈ 104–143, all x). The right-hand block
  (x ≈ 136–183, y ≈ 0–103) is **empty** apart from its first bin column.
- The capture cells fill a strip ~32 tiles wide and ~100 tiles tall along the left
  edge of the main block (x ≈ 48–79, y ≈ 0–108). That is the distance behind the
  failing capture clocks.

**Reading:**
- The area cuts made the design placeable: at 87.8 % HeAP never finished an iteration.
- With the default router the floor is the same size as the core-alone run 4's (14.3k),
  on a design ~20 % larger.
- Spreading (beta 0.45 against 0.5) lowers first-iteration overuse by 11 % but costs
  core timing (85.8 → 72.9 MHz).
- Neither beta gives a per-bin density target: the placer fills bins to 90–100 % and
  leaves a block of the PL empty.
- The capture clocks need the capture logic kept together.

### V3 (host, beta 0.4, bounded router; closure plan B0)

Files: `build/handoff/cp14_results2/out/V3/` (not in git). Fork binary, `--freq 100`,
`-o carry-trim=on`, `--router2-cong-mult 0.5 --router2-bb-expand-max 3`.

| after placement | V1, beta 0.5 | V3, beta 0.4 | P/V5, beta 0.45 |
|---|---:|---:|---:|
| `clk_core` (≥ 71.67) | 85.77 | 78.85 | 72.93 |
| `clk_px` (≥ 148.5) | 144.45 | **117.65** | 131.04 |
| `clk_sys` (≥ 125) | 80.75 | **119.02** | 112.94 |
| `clk_rd` (≥ 100) | – | 119.30 | – |
| LUT positions occupied | 32,669 | 33,398 (62 %) | 32,752 |
| router iteration 1, overused wires | 97,908 | 87,644 | 86,849 (default router) |

- HeAP took 2,071 s. Peak RSS 2,172 MB.
- **No router curve again:** this run still had the old 25-minute stall rule and was
  stopped after iteration 1 (the rule is fixed in `run.sh`, 21e1164, for later
  packages).
- Iteration-1 overuse by wire type: LUT inputs and their pin feeds 43 %, DOUBLE 16 %,
  SINGLE 9.5 %; long wires under 10 %. The pattern is the same as V5's.
- At beta 0.4 the placer does use the right-hand block (the heatmap shows overuse in
  grid x ≈ 128–175), but the capture clocks get worse (`clk_px` 117.65 MHz), so the
  capture logic is spread further. Spreading alone does not help the capture
  clocks; the core loses less than at 0.45 (78.85 against 72.93 MHz).

**HDMI I/O position** (from P's `placed.json`, `rtl/h264/eval/congestion/hier_labels.py`):
the HDMI SERDES are at grid x = 185 (TX y 21–30, RX y 82–86) and both MMCMs at
x = 178, on the right edge beside the block the placer leaves empty. The capture
logic, including the passthrough's own lane logic (`b.rxp`, `b.txp`, `b.core`), sits
at x ≈ 53–81. The capture region for closure plan A2 therefore goes on the right:
x 128–183, y 0–103 holds 13,600 LUT positions for ~6,800 capture positions.

### A1: a reloaded placement routes like the full flow (fork 878a25e, 68242b5)

`--no-pack --no-place` on a `--write` placement now builds the measured delay matrix
in `preRoute` (878a25e). No fork binary since f29e8ae could reload a placement at
all (carry DI check, fixed in 68242b5); the old 98,726 figure came from the openXC7
binary. Details: `vendor/nextpnr.md`.

| check, overused wires after router iteration 1 | full flow | reload, old | reload, new |
|---|---:|---:|---:|
| carry test design (VM) | 2,666 | 3,091 | 2,687 (+0.8 %) |
| 1: core alone, cp12f placement (host, package `cp12r`) | 72,014 | 98,726 | **72,066 (+0.1 %)** |
| 2: combined, CP14 beta 0.45 placement (host, package `cp14r`, job A) | 86,849 | – | **86,367 (−0.6 %)** |

- Check 1: 141 s on the host, peak RSS 1,889 MB (`build/handoff/cp12r_results/`).
- Check 2's figure is the user's reading of the host's `run.log` (PASS); the files are
  not on the VM yet.
- The small residue is not explained (the matrix depends only on the chipdb).
- `cp14r` also routes the same placement with the bounded-box and box-budget
  routers (jobs B, E).

### A4: core timing margin and fanout (RTL; fec61a0, f6ae6e7, 1466527, beb2d46)

Register copies for the nets at the top of CP14's router overuse list, with no P&R.
The proxies are per-block yosys (`synth_xilinx -flatten`): `ltp`, LUT / FF, and sinks
(cell input pins) per net in the synthesised netlist. Copies are FDRE primitives
(`s2_ldc_rep`, `p_refwin_rep`, `xil_ff_rep`) or registers that count on their own
value (`win2_k`), because yosys merges identical inferred flip-flops; every copy
below is present in the per-block netlist.

**Core (bit-exact).** `regress.py --quick --profile new --ab` against the RTL of
b469315: 54/54, with streams, reconstructions and FRAME lines (bytes, cycles)
identical.

| net (CP14 name) | sinks before | after | block: `ltp` | LUT | FF |
|---|---:|---|---|---|---|
| `u_x.u_ldc.hcol` | 356 | 4 copies, one per matrix row: 86 / 86 / 86 / 67 | `s2_ldc` 11 → **10** | 821 → 792 | 939 → 951 |
| `u_x.u_ldc.hrow` | 198 | 7 copies: 68 (row 3; rows 0–2 use one LUT each), operands 36 / 32 / 40 | | | |
| `u_x.u_ldc.rnd` | 127 | 4 copies, one per output: 31 / 31 / 31 / 20 | | | |
| `u_s1.u_sad.in_tag[5]` (= `s1_intra` `win[2]`) | 244 | 17, plus 4 copies per block column: 35 / 58 / 63 / 67 | `s1_intra` 14 → 14 | 4,855 → 4,882 | 4,695 → 4,699 |
| `u_win.l4_s[1]` / `[2]` | 896 / 768 | 12 copies of each (row bank × output word): 64 each | `p_refwin` 12 → 12 | 3,178 → 3,049 | 3,384 → 3,408 |
| `ly_tag_out[1:0]` (read address of `p_me`'s current-MB store, 88 RAM32M) | 265 pins | 4 copies of each bit, one per bank: 66 pins | `p_s1` 13 → 13 | 2,046 → 2,043 | 2,844 → 2,846 |
| `s1_row[3:2]` (its write address) | 88 | 4 copies of each bit: 22 | | (RAM32M 117 → 117) | |
| `u_mc.ca[3]` (= `sl`) | 24 | 2 + one copy per chroma memory: 11 / 11 | | | |

- The last three rows (beb2d46): the current-MB store is four 4-word banks with their
  own address copies (`ly_tag_rep` from `p_refwin`, `s1_row_rep` in `h264_core`); new
  ports on `p_refwin`, `p_s1`, `p_me`. `p_refwin` after it: LUT 3,047, FF 3,418. It has
  its own A/B run (54/54, identical) and `p_me` 3/3; broken copies caught by
  `run_variant.py p_me BUG=5`, `p_s1 ME_BUG=5`, `p_s1 MC_BUG=2`, `p_s1 WIN_BUG=6`.
  `s1_row_rep` has no broken variant of its own (the core bench and the regression
  cover it).
- `s2_ldc`: the matrix update now selects the butterfly output first, by registers
  only (a first version with the copies alone was `ltp` 12).
- `p_refwin`: with the shift operator the copies cost +257 LUTs again (as in run 5);
  written as a flat select per output word the stage is 129 LUTs smaller than before.
- `s1_intra` is +27 LUTs: the per-column decodes are no longer shared. The three
  blocks together are −131 LUTs, +40 FFs.
- Still one net: `s2_ldc`'s set load (`st == S_IDLE && coll_full`, a LUT output with
  329 sinks; 343 before). It was not in the overuse list.
- Benches (Icarus, `build/h264/cocotb_a4`): `s2_xform` 6/6, `s2_ipred` 5/5, `intra`
  4/4, `p_refwin` 2/2, `p_s1` 2/2, `core` 8/8; bench cycles/MB as before (`s2_xform`
  t6 128.9 / 109.8, `s2_ipred` t5 116.1 / 138.7).
- Broken copies, all caught: `s2_broken.py LDCREP=0..14` (each `s2_ldc` copy held at
  0), `ipred_broken.py WIN2_0..3`, `run_variant.py p_refwin BUG=5`.

**Capture side** (not bit-exact: the island decoder is one pixel clock later).

| net | sinks before | after |
|---|---:|---|
| `dec.ecc.done` | 292 | 3 (5 with `DEBUG = 1`); the queue loads on `ld_c`, 5 copies of 64–65 |
| `aud.a.rst_dec` | 227 (275) | 4; inside the decoder `rst_q` 33 (84); the queue rotates on `rc_c`, 5 copies of ≤ 64 |
| hsr / ssr shift enable (LUT of `isl`, `rst`) | 288 | `se_c`, 5 copies: 32 + 4 × 64 |
| `hdmi_pkt_parse` load enable (LUT of `pkt_valid`, `busy`, …) | 250 | per subpacket on a copy of `pkt_valid`: 56 flops each |

- `hdmi_island_dec` registers `rst` and `clr` once more and `hdmi_pkt_ecc` the tap:
  this is the extra tap pipeline stage. With the values one clock ahead, the enables
  above are registered per group and still equal the old expressions, so the decoder
  does the same one clock later. The audio latency grows by one pixel clock, ahead
  of the PTS stamp (unit 1/90000 s).
- `hdmi_rx_board`: `sys_rst_cnt != 15` is a register set from the next count (the
  same value in every clock), for `rx_clock_ctrl` and `edid_proxy`.
- No copies for `parse.ok`, `parse.rq`, `parse.sb` and the tap registers: their
  fanout is 1–9. Those paths (and the `edid_proxy` ones in the same list) need the
  capture logic placed together (A2).
- `hdmi_audio` (`CAPTURE_OUT = 1`): `DEBUG = 0` `ltp` 14 → 14, LUT 1,357 → 1,369, FF
  1,921 → 1,953; `DEBUG = 1` `ltp` 15 → 15, LUT 3,524 → 3,540, FF 6,408 → 6,444.
- The passthrough path is not touched. `sim/hdmi/run.py`: all 16 benches pass;
  `sim/capture` `capture_e2e` 1/1; `island_dec` with `BUG` = 1..4 (one copy's load or
  rotate dropped) fails. Not run on the board.

**Whole design:** `rtl/top/area.sh` (pack only) was not rerun: it needs nextpnr and
2.3 GB of free memory, which the VM did not have. The per-block sums are −136 LUTs,
+52 FFs for the core and +12 LUTs, +32 FFs for the capture side (`DEBUG = 0`).

**CAVLC V → S: not done.**
- A register between V and S delays every token by one clock. The frame's last word
  then leaves at least one clock later, so the regression's cycle counts cannot stay
  identical; that is outside this step's rule.
- It would not lower the block's depth alone either. Depth in front of each stage's
  registers (`h264_cavlc` alone, `ltp` 10): A 10, C 10, W 10, `slreg` (U) 10, S 10,
  run walker 10, other U 9, V 9. The ready chain from S back to W is 9.
- The two restructurings of run 5 (length sums in U → V; shift in two steps) are in
  06b-results. Moving the lengths one stage further up would put them behind the
  suffixLength chain, which is already at 10.

### A2/A3: soft placement regions and a LUT density target (fork 0a56d91, 95024cd)

Options, method and per-commit checks: `vendor/nextpnr.md`. Scratch files:
`build/tmp_a23/` (not in git).

**A2, `-o region=<prefix>:x0,y0,x1,y1`** (repeatable; `<prefix>:none` exempts; the
longest prefix wins). The prefix's CLB, BRAM and DSP cells get a `Region` constraint;
nothing is exclusive.

- **Matching on the combined CP14 netlist** (`-o region=b.:128,0,183,103
  -o region=b.aud.cap.:none`, stopped before placing; `region_check.py` against
  `hier_labels.py` on CP14's placement):
  - 72,441 of 72,477 cells labelled: 7,757 by name, 26,980 by a net they drive,
    37,703 by their neighbours (4 rounds);
  - 14,481 cells are `b.` in both labellings, 11 only in the reference, 5 only in the
    fork. LUT positions of the `b.` cells in CP14's placement: fork 6,502, reference
    6,504;
  - `b.` without `b.aud.cap`: 11,751 cells, 11,658 constrained (6,703 LUT cells, 4,388
    flip-flops, 496 CARRY4, 68 muxes, 3 block RAMs), 63 already placed, 30 pads left
    free; they need 3,941 to 6,703 LUT positions and the rectangle has 13,600;
  - `b.aud.cap`: 2,735 cells, 1,189 LUT positions. All its flip-flops are on `clk_rd`
    (FCLK0), and it holds the PS7.
- **Capture alone** (`cap_modea_top`, `build/cap_cut/area/final_cap_modea_top/flat.json`,
  `--freq 100`, placement only, seed 1; 8,294 LUT cells):

  | after placement | no region | `b.` in x 128–183, y 0–103 | the same, `b.aud.cap.:none` | region + `-o lut-density=0.70` |
  |---|---:|---:|---:|---:|
  | `clk_px` (148.5) | 149.12 | 183.99 | 166.50 | 198.65 |
  | `clk_sys` (125) | 154.61 | 141.94 | 137.97 | 162.87 |
  | `clk_rd` (100) | 137.21 | 132.87 | 128.39 | 134.25 |
  | `tclk_g` (148.5) | 469.70 | 529.66 | 473.93 | 590.32 |
  | LUT positions | 6,854 | 6,708 | 6,842 | 6,971 |
  | HeAP time on the VM | 142 s | 584 s | 215 s | 147 s |

  - With the region, all 14,537 constrained cells are inside the rectangle (the log's
    own count and `region_check.py` on the placed JSON agree); the 100 others are
    pads and cells that already had a bel.
  - The region alone lifts `clk_px` by 23 % and costs `clk_sys` 8 % and `clk_rd` 3 %;
    all stay above their targets. "No worse than without the region" therefore holds
    for `clk_px` only, unless the density target is on as well (last column: better
    than no region on every clock but `clk_rd`, −2 %).
  - Exempting `b.aud.cap` was worse on every clock than keeping it in the region.
    So the host package keeps all of `b.` in the region, and one extra job (D70X)
    tries the exemption on the combined design.
  - The 158.8 / 129.0 MHz in the plan are routed figures of another top
    (`hdmi_capture_top`); these runs were not routed.

**A3, `-o lut-density=F`**: the spreader fills at most the fraction F of the LUT
positions of a tile (see `vendor/nextpnr.md` for how cells are turned into positions).

- **Capture alone in its region**, LUT occupancy of the 8×8-tile bins that are at
  least 25 % full:

  | | bins | mean | median | above 80 % | above 90 % | max |
  |---|---:|---:|---:|---:|---:|---:|
  | region only | 54 | 79 % | 91 % | 33 | 27 | 100 % |
  | region + `-o lut-density=0.70` | 68 | 67 % | 65 % | 16 | 4 | 97 % |

  - The target holds on average, not per bin: it steers the spreader, and the
    legaliser and carry chains (whose LUTs move with their CARRY4) still make dense
    spots. "No bin above ~80 %" is **not** met on this design.
  - The refinement (SA) does not undo the spreading: a run without it gave nearly the
    same map (a first version; 17 against 15 bins above 90 %).
  - A first version scaled only the capacity left after the carry LUTs of a tile; it
    left 15 bins above 90 %. The committed one subtracts them from the tile's target.
- **Core alone on the VM: no result.** A run of Run 4's netlist at 0.72 (first
  version of the capacity) was stopped after 13 HeAP iterations and 40 minutes, at
  the user's decision to keep long placements off the VM. What its log shows:
  - iterations took 44–377 s (the first 604 s), against 97–485 s for the fork binary
    without the option on the VM (`build/h264/pnr_core_t2/pnr.log`): the option does
    not slow an iteration;
  - legal wirelength was still falling: 1.56M at iteration 13, against the 0.5
    baseline's best of 1.76M (iteration 6 of 11, `cp12f`). HeAP stops after five
    iterations without a better legal placement, so with the option it runs more
    iterations. Expect longer placements, not stalls;
  - LUT cells per position settled at 1.20–1.24.
- **Default unchanged:** without the options the carry test design gives frames
  identical to `68242b5`, and with `-o carry-trim=on` identical to the
  hardware-checked build, for both commits.

**On the host** (`rtl/h264/eval/handoff/make_cp14d.sh`): package `cp14d` places the
combined design at 0.75 / 0.70 / 0.65 with the capture region, at 0.70 without, and at
0.70 with `b.aud.cap` exempt; package `cp12d` places the core alone without a target
(the fork binary's own baseline) and at 0.72 / 0.65 / 0.78. Gates after placement:
`clk_px` ≥ 155, `clk_sys` ≥ 130, `clk_core` ≥ 82, `clk_rd` ≥ 100 MHz.

### A5: front-end area budget, stand-in and bring-up status path

The draft top lacks Phase 7's colour converter, raster → MB-tiled writer, MB feeder, AXI
masters and NAL writer. None of them exists in `rtl/` yet, so all of it is a stand-in.
Nothing here was placed or routed, and the whole design was not resynthesised (that is A6).

**Estimate.** Each block was sketched as RTL (`rtl/top/fe_standin.v`: the datapath of the
real block in its planned clock domain, not functional and not checked against a model)
and synthesised alone (`rtl/top/blk_syn.sh`, yosys `synth_xilinx -flatten -abc9`). The
allowance column is for what a sketch leaves out.

| block | clock | sketch LUT | sketch FF | RAMB36 eq. | DSP | allowance (LUT) | left out of the sketch |
|---|---|---:|---:|---:|---:|---:|---|
| colour converter: 3 × 3 matrix + offsets, coefficient select, clamp, 4:2:0, crop, frame select | pixel | 156 | 125 | 0.5 | 9 | 144 | YCbCr 4:2:2 input, AVI decode, 1080 → 1088 padding, frame-rate decision |
| input-frame writer: byte packers, two dual-clock FIFOs, tiled addresses, 3 buffers, HP write | pixel + FCLK0 | 456 | 760 | 2 | 0 | 100 | AW/W overlap for throughput, overflow recovery |
| MB feeder + its AXI read master | core | 192 | 291 | 0 | 0 | 50 | abort and flush |
| reference store: AXI read and write masters | core | 164 | 246 | 0 | 0 | 56 | error paths, reset drain |
| NAL writer + its AXI write master, index RAM | core | 568 | 417 | 1.5 | 0 | 82 | frame abort, AXI error per frame |
| encoder registers (second GP0 split, `axi_regif`, docs/encoder-interface.md map), sequencer | FCLK0 + core | 460 | 670 | 0 | 0 | 130 | soft reset across the domains, FILL / WR_PTR, watchdog handshake |
| **sum of the blocks** | | 1,996 | 2,509 | 4 | 9 | 562 | |

- **Estimate for the front end: ~2,400 LUT, ~3,300 FF, 4 RAMB36 eq. (3 RAMB36 + 2 RAMB18),
  9 DSP48E1, ~11 LUT-RAM positions.** Flat, the sketches come to less than their sum
  (1,862 LUT with the harness, about 1,760 without); the estimate is that plus the
  allowance, rounded up.
- Assumptions:
  - Colour matrix in DSP48E1: nine multiply-adds, each one DSP (A/B, M and P registers,
    the C-port adder; no PCIN cascade, whose placement in the fork is untested).
    yosys infers them from `p <= a * k + c`.
  - FIFOs and the line buffer in block RAM: luma and chroma dual-clock FIFOs (512 × 70 and
    512 × 68), the NAL data FIFO (512 × 64), a 1024 × 18 chroma line buffer, and the index
    FIFO as a 512 × 32 dual-clock RAM read straight by the register block.
  - HP ports as in the sketch: input-frame writes on FCLK0, everything else on the core
    clock (an HP port has its own clock input, so the feeder, the reference store and the
    NAL writer need no clock crossing). Which HP port carries what is not decided.
  - The register map is the draft in docs/encoder-interface.md, with its 32-bit counters.
- Against PLAN.md §9: "colour conversion + MB-tiled write" is ~860 LUT, 2.5 RAMB36, 9 DSP
  here (planned 1–2k, ~3, 6–9), and the rest ~1,550 LUT, 1.5 RAMB36, inside "DDR rings,
  index FIFOs, AXI, regs" (3–5k, which also covers the capture engine, ~760).
- In LUT positions this is not measured. The capture design has 1.38 positions per
  yosys LUT (carry and LUT-RAM positions included), which would make it ~3,300 positions,
  ~6 % of the device, on top of the draft's 61.6 % placed.

**Stand-in** (`mode_a_draft_top` `FE_STANDIN = 1`; default 0):
- `fe_standin` takes the place of the kept sink on the video tap and of the LFSRs on the
  core's pixel input, NAL ready, reference-store channels and per-frame control. The
  core's start, reset and unrelated inputs stay on the LFSRs.
- Clock domains: the recovered pixel clock (converter, packers, FIFO write sides), FCLK0
  (input-frame write master, registers; `hdmi_rx_board` now exports it as `ps_clk`) and
  `clk_core` (the rest). No new clock, BUFG or pin: one registered bit per domain is
  XORed into the two PMOD pins.
- The allowance is filler (`fes_pad`, `PAD = 1`): registered LUT6 stages, 144 LUTs in
  the pixel domain, 180 on FCLK0, 232 on the core clock.
- **Not modelled:** the PS7 side of the new AXI ports. `ps7_axi` has HP0 and GP0 only, so
  the stand-in's GP0 slave and HP masters end in a harness (LFSR inputs, XOR-reduced
  outputs: ~120 LUT and ~970 FF that the real design will not have). The pull of those
  ports towards the PS7 edge is therefore missing from the placement.
- Measured (yosys, `rtl/top/blk_syn.sh fe_standin fe`):

  | | LUT | FF | LUT-RAM / SRL eq. | CARRY4 | RAMB36 eq. | DSP48E1 |
  |---|---:|---:|---:|---:|---:|---:|
  | estimate | ~2,400 | ~3,300 | ~11 | | 4 | 9 |
  | stand-in, `PAD = 1` | 2,460 | 4,247 | 11 | 256 | 4.0 (3 RAMB36 + 2 RAMB18) | 9 |
  | stand-in, `PAD = 0` | 1,862 | 3,569 | 11 | 256 | 4.0 | 9 |

  The FF count is above the estimate by the harness (~120 LUT, ~970 FF). yosys `ltp` of the
  flat stand-in: 20 cells, CARRY4s included. It is not tuned for timing: if a stand-in path
  turns up as critical in phase B, that says little about the real block.
- Bench: `sim/top/run.py` (smoke only, as the logic is not functional). Two copies run on
  the same inputs: after six small frames every block has been active (10,240 pixels
  converted, 1,217 input-frame write bursts, 9,343 feeder beats, 46 NAL bursts, an index
  entry), the three observation bits toggle, and the copies agree. One flipped pixel bit
  in one copy then shows on the pixel-clock and FCLK0 observation bits, one flipped
  reference address bit on the core-clock one.
- The draft top elaborates in both variants (yosys `hierarchy -check`, 403 MB). With
  `FE_STANDIN = 0` the core harness is unchanged (`mode_a_draft_core` with the core as a
  black box: the same cells as before), and `cap_audio` with `EXT_ST = 0` has the same
  coarse netlist as before; so `FE_STANDIN=0 STATUS_GP0=0` is the pre-A5 design.
  `rtl/top/area.sh` takes `FE_STANDIN=0|1` and `STATUS_GP0=0|1`; it was not run.
- The passthrough is untouched: no edit to the PHYs, `hdmi_rx_core`, the repeater or
  the TX path. `hdmi_rx_board` gained status wiring and the `ps_clk` output only.

**Bring-up status path for `DEBUG = 0`** (item iii5 of 07-capture-area.md): four words in
the capture engine's GP0 registers, not a reduced JTAG chain.
- Why GP0:
  - No new clock. A JTAG chain needs a BSCANE2, a seventh BUFG for TCK and a TCK domain
    crossing into the pixel and system clocks. The GP0 words cross into FCLK0, which the
    capture engine already has, with two flops per bit.
  - Cheaper: **+39 LUT, +181 FF** (capture engine with and without,
    `rtl/hdmi/tools/area/gp0_status_cost.v`: 723 → 762 LUT, 983 → 1,164 FF), against
    the ~150 positions estimated for a 64-bit JTAG status.
  - Readable two ways: by the pump, and over JTAG through the ARM DAP without software.
  - It needs the PS configured (FCLK0, level shifters). In mode A that is always so, and
    LED0–3 still show RX lock and errors without it.
- What: `hdmi_rx_board` `STATUS_GP0 = 1` (default 0; the draft top turns it on) builds
  `hdmi_gp0_status` and passes its words to `cap_audio` (`EXT_ST`) at 0x43C00058–64:
  HDMI_ST (MMCM, IDELAY, lane and deskew locks, HDMI, HPDs, clock class, DRP error,
  errors in the last second, a sticky error flag cleared by a write, core MMCM lock,
  layout version), HDMI_MODE, HDMI_TOTAL, HDMI_CLK (kHz). Field map:
  docs/capture-interface.md "HDMI_ST". The audio sample rate is not in it: every audio
  block header carries it. `DEBUG = 0` and `DEBUG = 1` are otherwise unchanged, and with
  `STATUS_GP0 = 0` the four addresses read 0 as before.
- Reading it on the board:
  - `mirrorctl status` (pump's `status` reply, also its console report) ends with
    `hdmi_st=<hex> hdmi_mode=WxH hdmi_total=WxH hdmi_khz=N`.
  - `jtag/bringup.sh hdmist [clear]` reads and decodes the words over the ARM DAP with
    nothing running on the CPU (`hdmi_st` in `jtag/regs.tcl`).
  - The eye scan sets the sticky flag at every (re)lock: clear it once, then watch it.
- Benches: `sim/hdmi` `gp0_status` (field positions, sticky flag), `sim/capture`
  `cap_status` / `cap_status_off` (read back through the synchronisers, the clear
  toggle, 0 with `EXT_ST = 0`) and `capture_e2e` (after lock: flags, mode 32 × 6, totals
  152 × 13, 148,500 kHz; the sticky flag reads back and a register write clears it across
  both clock crossings). All of `sim/hdmi/run.py` (17 benches) and `sim/capture/run.py`
  (6 benches) pass.
- Broken variants, all caught: HDMI_MODE reading the TOTAL word, the clear toggle on any
  write, one synchroniser bit stuck (`cap_status` fails); the sticky flag ignoring the
  write toggle, a clear winning over an error in the same clock, `err_last` and
  `err_sticky` swapped (`gp0_status` fails).
- Not run on the board: the status words, `jtag/bringup.sh hdmist` and the pump's
  status line (the pump builds; `hdmist` attaching to a running CPU is untested).

### A6: resynthesis with A4 and A5 (pack only, 2026-12-12)

`rtl/top/area.sh` at 74b7bb5, fork binary 95024cd, `-o carry-trim=on`; netlists in
`build/mode_a_fe0/` and `build/mode_a_fe1/` (`top.json`, `top.xdc`).

| pack only | CP14 (7a0b3ea) | `FE_STANDIN=0` | `FE_STANDIN=1` |
|---|---:|---:|---:|
| SLICE_LUTX cells | 41,084 | 40,949 | 43,994 |
| LUT positions, lower bound | 23,230 | 23,262 | 25,178 |
| LUT positions, upper bound | 37,525 (70.5 %) | 37,392 (70.3 %) | 40,316 (75.8 %) |
| flip-flops | 27,600 | 27,875 | 31,709 |
| CARRY4 | 3,436 | 3,435 | 3,691 |
| RAMB36 / RAMB18 | 58 / 3 | 58 / 3 | 61 / 5 |
| DSP48E1 | 25 | 25 | 34 |

- A4 and the status words together leave the area where it was (−133 positions in
  the upper bound, +275 flip-flops).
- The front-end stand-in adds 2,924 positions to the upper bound (5.5 % of the
  device), 3,834 flip-flops, 256 CARRY4, 9 DSP and 3 RAMB36 + 2 RAMB18. The fork packs
  its DSP48E1s and dual-clock block RAMs without errors.
- Neither netlist has been placed yet.

### cp14r: router variants on the CP14 placement (host, reload flow)

Files: `build/handoff/cp14r_results/` (not in git). One placement (CP14, beta 0.45,
no regions, the netlist before A4), three routers, fork 68242b5. The user stopped
each job by hand once its trend was clear, so nothing ran to the stop rule.

Overused wires per router iteration:

| iteration | A: default | B: `--router2-cong-mult 0.5 --router2-bb-expand-max 3` | E: `--router2-cong-mult 0.5 --router2-bb-budget` |
|---:|---:|---:|---:|
| 1 | 86,367 | 86,367 | 87,432 |
| 2 | 37,847 | 60,285 | 57,118 |
| 4 | 15,654 | 30,735 | 27,442 |
| 6 | **13,528** (floor) | 18,237 | 14,673 |
| 8 | 14,381 | 12,261 | 9,128 |
| 10 | 17,279 (stopped) | 9,765 | 6,274 |
| 12 | | 8,997 | 5,051 |
| 14 | | **8,633** (floor) | 4,133 |
| 16 | | 9,199 | 3,750 |
| 18 | | 10,472 (stopped) | 3,449 |
| 19 | | | **3,251** |
| 20 | | | 3,281 (stopped) |

- **A** repeats V5 (floor 13,898 at iteration 6 there, 13,528 here), so the reload
  flow reproduces the full flow beyond iteration 1 as well.
- **B** (bounded box) lowers the floor by 36 % and then diverges like A.
- **E** (box sized from timing) is the first router to keep falling on the combined
  design: 3,251 at iteration 19, a quarter of A's floor. Its gain per iteration had
  shrunk to ~150–200 wires and iteration 20 rose by 30, so it was flattening near 3k,
  not converging. Peak RSS 1,956 MB; 20 iterations took about 2 h 20 min on the host.
- At E's iteration 6, 57 % of the overuse is on LUT inputs and their pin feeds, 30 %
  on SINGLE/DOUBLE wires (A at its floor: 38 % and 43 %). The box budget removes
  short-wire detours; what is left is LUT-pin contention, which is the placement's
  local density.
- The nets with the most overuse at E's iteration 6 are the ones A4 has since given
  copies: `u_x.u_ldc.hcol` (214), `hrow` (181), `u_s1.u_sad.in_tag[5]` (130),
  `b.aud.a.dec.ecc.done` (130), `u_win.l4_s[2]` (106), `u_x.u_ldc.rnd` (78). The
  others in the top ten are anonymous abc LUT outputs.
- Heatmaps exist for iterations 1, 5 and 6 of each job (and E's later ones only in
  its log), so there is no per-net list at E's floor.

**Reading:** on a placement packed to 90–100 % per bin, with the old netlist and no
regions, the box-budget router already comes within reach of the plan's routing
gate (a floor below ~3k and falling). Density relief (A3), the capture region (A2)
and the fanout copies (A4) each attack what is left. `cp15` takes E's settings as
its main router and keeps the default router as the baseline; B is dropped.

### A5 follow-up: the user's answers (2026-12-12)

- **Which HP port carries what:** not decided by the user. It stays an
  implementation decision for the Phase 7 PL task; the estimate's assumption stands
  (input-frame writes on FCLK0, feeder, reference store and NAL writer on the core
  clock).
- **1080 → 1088 padding rows and YCbCr 4:2:2 input:** be conservative: budget the
  colour converter as handling both. They are inside the 144-LUT allowance of the
  estimate, not in the sketch, so the stand-in already carries them as filler.
- **PLAN.md §9** now carries the A5 estimate, until the real blocks give a
  measurement.

### cp12d: density target on the core alone (host, placement only)

Files: `build/handoff/cp12d_results/` (not in git). Run 4's core netlist, fork 95024cd,
`--placer-heap-beta 0.5`, `--freq 91`, no carry options.

| job | `-o lut-density` | HeAP iterations | best legal wirelength (iteration) | `core.clk` after placement | HeAP time | LUT positions | occupied bins at 90 %+ / 80 %+ |
|---|---|---:|---:|---:|---:|---:|---:|
| K65 | 0.65 | 29 | 1.36M (24) | **83.27 MHz** | 3,494 s | 29,252 (55.0 %) | 69 / 115 of 214 |
| K50 | none | 28 | 1.47M (23) | **79.59 MHz** | 3,995 s | 29,084 (54.7 %) | 68 / 134 of 215 |
| K72 | 0.72 | 10 | 1.77M (5) | 66.94 MHz | 2,978 s | 28,411 (53.4 %) | 131 / 154 of 187 |
| K78 | 0.78 | 10 | 1.91M (5) | 63.36 MHz | 3,106 s | 27,972 (52.6 %) | 128 / 144 of 181 |
| Run 4 (openXC7 binary, for reference) | none | 11 | 1.76M (6) | 69.51 MHz | 1,101 s (VM) | – | – |

"Occupied bins" are the 8×8-tile bins at least 30 % full, read from the one-digit
density maps (`summary/K*-lut-density.txt`).

- **Fmax follows the legal wirelength, and the wirelength follows the number of HeAP
  iterations.** HeAP ends after 5 iterations without a better legal placement
  (`placer_heap.cc:317`, `stalled < 5`). K72 and K78 ended that way at iteration 10.
  K50 passed the same plateau by 1.5 % at iteration 8 (2,035,499 against 2,067,048)
  and then improved until iteration 23; K65 likewise until 24. Iterations after the
  12th took 5–60 s each, against 100–1,000 s for the first ones.
- **The density target does not lower the local density.** K65 has as many bins above
  90 % as K50. "No occupied bin above ~80 %" fails in all four. K72 and K78 are denser
  only because they stopped at an early, compact placement.
- Whether 0.65 helps timing (83.27 against 79.59 MHz) or K65 was luckier with the stop
  rule cannot be told from one run each.
- K50 and K65 fill the left block and the bottom rows and leave the right-hand block
  (x from 136, y 0–103) nearly empty: the rectangle planned for the capture region.
- The 69.51 MHz gate in the package was Run 4's figure, a placement that stopped at
  iteration 11.

### cp14d: capture region and density target on the combined design (host)

Files: `build/handoff/cp14d_results/` (not in git). CP14 netlist, fork 95024cd,
`--freq 100`, `-o carry-trim=on`, placer beta at its default. **No placement came back.**

| job | options | result |
|---|---|---|
| D75 / D70 / D65 | `-o lut-density` 0.75 / 0.70 / 0.65, `-o region=b.:128,0,183,103` | error in HeAP iteration 1 after ~1,530–1,600 s |
| D70X | as D70, `-o region=b.aud.cap.:none` | the same error after 1,074 s |
| C70 | `-o lut-density=0.70`, no region | stopped by the user: 5 iterations (480–890 s each), legal wirelength 4.30M → 2.57M; the user saw it diverge after that |

- The error: `Unable to find legal placement for cell ... CARRY4 after 656614442
  attempts`. The cell is a capture-side carry chain, so one the region constrains:
  `rtl/ps7/cap_fifo.v:25` in D65/D70/D75, `rtl/hdmi/edid_proxy.v:509` in D70X (where
  `cap_fifo` is exempt).
- The capture design alone placed with the same region and density (A2/A3 above), so
  the failure needs the core.
- Reading, from the source, not reproduced: the region is not exclusive, core chains
  are legalised into the rectangle, and a placed chain is ripped up only as a last
  resort (`placer_heap.cc`, `chain_ripup_radius`), while the constrained chain's
  search is clamped to the rectangle.

**Consequences:** `cp15` waits for two fork changes: a settable HeAP stall limit and
a region legalisation that works next to unconstrained chains. The density option
gets no more work for now; 0.65 stays as one variant. Package `cp12dr`
(`rtl/h264/eval/handoff/make_cp12dr.sh`) routes the K65 and K50 placements with the
box-budget router (and K65 with the default router) in the reload flow.

### cp12dr: the core alone routes (host, reload flow)

Files: `build/handoff/results-cp12dr.tgz` (not in git). Run 4's core netlist, the K65
and K50 placements of cp12d, fork 95024cd, `--freq 91`, no carry options.

| job | placement | router | overused wires per iteration | result | `core.clk` |
|---|---|---|---|---|---:|
| A65 | K65 (83.27 MHz after placement) | default | 63,147 / 19,876 / 5,449 / 1,680 / 652 / 315 … 0 at iteration 35 | **routed**, 702 s | **69.16 MHz** |
| E65 | K65 | `--router2-cong-mult 0.5 --router2-bb-budget` | 63,812 / 35,276 / 19,132 / 10,205 / 5,052 / 2,405 … 0 at iteration 30 | **routed**, 1,763 s | **70.01 MHz** |
| E50 | K50 (79.59 MHz) | box budget | 69,973 / 45,987 / 32,228 / 23,957 (iteration 4) | no end line in `run.log`: not finished | – |

- **First routed result of the core** (0 overused wires, `top.fasm` written), with both
  routers. Run 4's own placement of the same netlist (legal wirelength 1.76M, HeAP
  stopped at iteration 11) had a default-router floor of 14,302 and diverged; K65
  (1.36M, 29 iterations) starts 12 % lower and converges. So the routing problem of
  the core alone was the placement the HeAP stop rule left, not the router.
- **Routing costs 16 % of the post-placement estimate**: 83.27 → 70.01 MHz (box
  budget) and 69.16 MHz (default). The worst path is 4.72 ns logic and 9.57 ns
  routing. Peak RSS 1.75–1.78 GB.
- Against the 71.67 MHz target the routed core is 2.3 % short. This is Run 4's
  netlist: it has none of the run-5 timing fixes, the carry cuts or the A4 fanout
  copies.
- The default router is faster here (12 min against 29) and ends 1.2 % slower.

### cp15a: the combined draft design routes (host, 2026-12-13)

File: `build/handoff/results-cp15a.tgz` (not in git; job E65 was still running
when it was collected). Netlist `build/mode_a_fe0` (draft top: capture + core,
after A4, no front-end stand-in), fork `95024cd`, `--freq 100`, `-o carry-trim=on`,
no region, the stock HeAP stop rule.

**Placements:**

| | P65: beta 0.5, `-o lut-density=0.65` | P50: beta 0.5 |
|---|---:|---:|
| HeAP / SA time | 3,632 s / 255 s | 8,462 s / 330 s |
| LUT positions | 33,463 (62.9 %) | 33,615 (63.2 %) |
| `clk_core` (gate 82) | 84.43 | **90.19** |
| `clk_px` (gate 155) | **178.99** | 116.54 |
| `clk_sys` (gate 130) | 108.67 | 120.34 |
| `clk_rd` (gate 100) | 109.17 | 117.72 |
| `tclk_g` | 406.17 | 444.05 |

**Routing** (reload flow), overused wires per iteration:

| job | placement | router | curve | result |
|---|---|---|---|---|
| E50 | P50 | box budget | 76,013 / 41,457 / 22,779 / 12,239 / 6,440 / 3,312 / 1,843 / 1,097 / … / 0 at 45 | **routed**, 1,727 s |
| E65 | P65 | box budget | 81,358 / … / 2,010 at 12, still falling | running when collected |
| A65 | P65 | default | 80,567 / … floor 3,873 at 9, then rising | stopped by the rule at 17 |

**First routed combined design.** E50, routed figures (`clk_core` 81.72,
`clk_px` 114.55, `clk_sys` 109.53, `clk_rd` 114.44, `tclk_g` 418.94 MHz):
- `clk_core` **81.72 MHz against the 71.67 MHz target: passes with 14 %
  margin** (−9.4 % from placement, less than the core alone's −16 %).
- The capture clocks fail: `clk_px` 114.55 against 148.5, `clk_sys` 109.53
  against 125. P50 placed the capture logic far apart (116.54 after
  placement); P65 placed it well (178.99) but lost `clk_sys` and 6 MHz of
  core. A placement that keeps the capture logic together is still needed
  (the region fix in the fork).
- **Caveat: the reload flow loses the derived clock constraints.** The router
  log has none of the placement's 16 "Derived frequency constraint" lines and
  reports every clock "at 100.00 MHz". So the router optimised `clk_px` for
  100 instead of 148.5 MHz (and the core for 100 instead of 71.7): the
  routed capture figures may improve once the router knows the real target.
  A fork fix is in work; until then use the full flow for jobs where the
  capture clocks matter.

The plan from here: [docs/prompts/closure-plan-mode-a.md](../prompts/closure-plan-mode-a.md).
