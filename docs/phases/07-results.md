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

## Front end and the real mode A top (2026-12-12/13)

The capture front end replaces the draft top's stand-in: the video half
`fe_video` (`rtl/fe/`) and the encoder half `enc_top` (`rtl/enc/`), split by the
contract in [docs/frontend-interface.md](../frontend-interface.md), and the real top
`rtl/top/mode_a_top.v` (`hdmi_rx_board` with `CAPTURE = 2`, `ps7_mode_a` with HP0–3,
`fe_video`, `enc_top`). Everything is verified in simulation only.

Summary:
- **Whole-PL bench `sim/enc/run.py pl` 2/2** (video on the tap → DDR → feeder → core →
  reference frames and NAL ring → index; ffmpeg decode == reconstruction in DDR; a
  periodic IDR, two dropped frames and the IDR after them). Re-run after the motion
  merge (f73c389) with the bench model following the core's motion parameters
  (a8fa4b3, e104572): fast 32/32, `enc_core` 4/4, `core_ref` 1/1, broken 19/19, `pl` 2/2.
- **Video half:** 46/46 tests and 24/24 broken-variant runs on the final RTL (506c105);
  1,116 LUT, 1,438 FF, 3.0 RAMB36 eq., 9 DSP; drain after the last row fits every mode's
  vertical blanking (1080p60 84 % margin).
- **Encoder half:** `enc_top` 1,513 LUT (core excluded), depth 10 / 9 LUT levels on
  FCLK0 / core clock.
- **Real top** (`build/mode_a_top_m`, master 9f550b6, after the motion merge): yosys
  synthesis completes; pack-only upper bound **41,054 LUT positions (77.2 %)**,
  lower bound 25,408; 30.7k FF, 3,856 CARRY4, 61 RAMB36 + 6 RAMB18, 34 DSP.
- **Board test items** found here: the S_AXI_HP ports' acceptance rate for the video
  half's many small bursts (16-byte luma, 8-byte chroma) and their write-response
  latency (with B responses 30–60 clocks late, 8 outstanding bursts limit 1080p60);
  HP2/HP3 on a fabric clock; IRQF2P[1].
- The SPS VUI signals the chroma siting the front end produces (type 1), Phase 7
  checklist.

The two halves' own results follow; their drafts in `docs/phases/data/fe/` and
`docs/phases/data/enc/` now point here.

### Video half (`rtl/fe/`, `fe_video`): section draft for 07-results

Written 2026-12-12. Simulation and yosys only: nothing here was placed, routed or run on
the board. Contract: [docs/frontend-interface.md](../frontend-interface.md).

#### What was built

`fe_video` listens on the capture tap of `hdmi_rx_board` (it has no output towards the
HDMI side) and writes the frames to encode into three input buffers in DDR, MB-tiled as
docs/h264-core.md D8 / §4.1, then hands them to the encoder half.

| module | clock | function |
|---|---|---|
| `fe_frame` | pixel | frame selection (mode supported and stable, input format, frame-rate rule), PTS, markers, line / frame checks |
| `fe_csc` (+ `fe_mac`) | pixel | YCbCr 4:2:2 unpack and chroma interpolation, 3 × 3 matrix in 9 multiply-adds, clamp |
| `fe_ds` | pixel | column padding to multiples of 16, 4:2:0 by 2 × 2 mean (1024 × 18 line buffer) |
| `fe_pack` | pixel | 64-bit beats, frame header and terminators for the two FIFOs |
| `fe_afifo` × 2 | pixel → FCLK0 | dual-clock FIFOs, 512 × 67 (luma, chroma) |
| `fe_inwr` | FCLK0 | tiled addresses, row padding, AXI3 write master, 3 buffers, hand-off / release / drop |
| `fe_video` | both | top; synchronisers (`sync_bits`, `pts_sync` from rtl/hdmi), video-reset stretch, `fe_err` |

Generated: `rtl/fe/fe_csc_coef.vh` from `rtl/fe/gen_csc.py` (`--check` verifies it).

##### Ports of `fe_video`

| port | dir | width | clock | meaning |
|---|---|---:|---|---|
| `vid_clk`, `vid_rst` | in | 1 | – | recovered pixel clock and its reset (asynchronous assertion allowed) |
| `vid_tap` | in | 28 | pixel | {de, hsync, vsync, hdmi, rgb[23:0]} |
| `vid_mode` | in | 53 | pixel | {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total} |
| `vid_avi` | in | 21 | pixel | {avi_valid, vic[7:0], yq[1:0], q[1:0], ec[2:0], c[1:0], y[2:0]} (new board output, added by the encoder half) |
| `pts_gray` | in | 33 | any | shared 90 kHz PTS, Gray code; synchronised into the pixel clock here |
| `ps_clk` | in | 1 | – | FCLK0 |
| `fe_enable`, `fe_cfg[31:0]`, `in_base[31:0]`, `axi_cache[3:0]`, `axi_prot[2:0]` | in | | FCLK0 | as the contract; `fe_cfg[0]` output full range, `[1]` every frame |
| `rel_valid`, `rel_buf[1:0]` | in | | FCLK0 | release |
| `frm_valid`, `frm_ready`, `frm_buf[1:0]`, `frm_pts[32:0]`, `frm_mbw[7:0]`, `frm_mbh[7:0]`, `frm_flags[7:0]` | out / in | | FCLK0 | hand-off |
| `drop_pulse`, `fe_err[3:0]` | out | | FCLK0 | as the contract; `fe_err[3]` = internal framing error |
| `hp_awaddr[31:0]`, `hp_awlen[3:0]`, `hp_awcache[3:0]`, `hp_awprot[2:0]`, `hp_awvalid`, `hp_awready`, `hp_wdata[63:0]`, `hp_wstrb[7:0]`, `hp_wlast`, `hp_wvalid`, `hp_wready`, `hp_bresp[1:0]`, `hp_bvalid`, `hp_bready` | | | FCLK0 | AXI3 write master, same subset and names as `cap_audio` (AWSIZE = 3, AWBURST = INCR, one ID: tie off in the PS7 wrapper) |

Parameters: `IN_STRIDE` (4 MiB), `FIFO_AW` (9), `HALVE_BELOW` (2400 ticks), `MAXO` (8
bursts outstanding), `BUG` (bench self-test, 0).

#### Decisions taken here (implementation level)

- **Frame-rate rule.** The frame period is measured between vsync edges with the 90 kHz
  PTS. Under 2400 ticks (faster than 37.5 fps: 50, 59.94, 60 fps, and anything faster,
  which is then also only halved) every second frame is taken; otherwise every frame.
  `fe_cfg[1]` takes every frame.
- **When a frame is captured.** Judged at its first active pixel: mode not interlaced,
  1..1920 × 1..1088, and equal (all of `vid_mode`) to the mode at the previous frame's
  first pixel; input format supported and unchanged; output range unchanged. So the first
  frame after any change is skipped and the next one carries `frm_flags[0]`. During the
  frame every line must have `h_active` pixels and `v_active` lines must arrive before the
  next vsync, else the frame is abandoned (never handed over).
- **Input format from the AVI InfoFrame.** DVI or no InfoFrame: RGB full. RGB: Q = 1
  limited, Q = 2 full, otherwise limited for CE formats (VIC ≥ 2) and full for IT. YCbCr
  4:4:4 and 4:2:2: YQ = 1 full, otherwise limited; BT.601 if C = 1, or C = 3 with EC = 0,
  2, 3, or C = 0 with ≤ 576 lines; otherwise BT.709. BT.601 input is converted to BT.709
  (the full 3 × 3 matrix is there anyway). BT.2020 is treated as BT.709 (not converted).
  Y ≥ 3 (4:2:0): unsupported, `fe_err[2]`.
- **Arithmetic.** 12-bit inputs (8-bit codes << 4; a 4:2:2 source's 12 bits are used in
  full), coefficients with 16 fraction bits (18-bit signed, the DSP48E1 B port), offsets
  with the rounding half, >> 20, clamp to 0..255 in both output ranges (limited-range
  output keeps excursions below 16 / above 235 that the source sends). Coefficients are
  derived with exact fractions from Kr, Kb and the range definitions; for RGB inputs the
  row sums are made exact, so grey gives Cb = Cr = 128 and black / white land on their
  codes. Twelve sets (6 input types × 2 output ranges).
- **4:2:2 input.** The chroma pair is co-sited with the even pixel; the odd pixel gets the
  mean of its pair and the next one (the pair itself at the line end), i.e. linear
  interpolation to 4:4:4 before the matrix.
- **Chroma siting of the 4:2:0 output: centre of the 2 × 2 block** (H.264
  `chroma_sample_loc_type` 1, the MPEG-1 / JPEG siting), because the brief's 2 × 2 mean
  produces exactly that; with the interpolation above this holds for 4:2:2 input too
  (the horizontal mean of the co-sited and the interpolated sample is 3/4 C[k] + 1/4
  C[k+1], the value half a luma pixel to the right). The encoder half should signal it
  in the VUI (`chroma_loc_info_present_flag = 1`, both fields 1); without it a decoder
  assumes type 0 and shows chroma shifted by half a luma pixel horizontally.
- **Padding.** Columns: the last pixel is repeated in the pixel domain (before the chroma
  mean), using up to 15 clocks of horizontal blanking. Rows: the writer repeats the bursts
  of the last luma row and of the last chroma row for the padding rows (no line buffer;
  the extra bursts wait in the FIFOs and drain in the vertical blanking). So padding
  chroma rows repeat the last chroma row. Odd heights: the last row's chroma is the row
  paired with itself.
- **Buffers and errors.** `fe_enable` = 0 frees all three buffers and clears `fe_err`
  (agreed, now in the contract). A frame is handed over only after both FIFO streams ended
  cleanly, the writer's own MB / row counts agree with the header, and every B response
  has arrived as OKAY.

#### DDR write rate

Per frame 8,160 MBs × 384 B = 3,133,440 B, as 16-byte luma bursts (2 beats) and 8-byte
chroma bursts (1 beat): for 1920 × 1080, 120 × (1080 + 8) luma and 2 × 120 × (540 + 4)
chroma bursts = **261,120 bursts, 391,680 beats per frame**.

| | bytes/s | bursts/s | beats/s |
|---|---:|---:|---:|
| 30 encoded frames/s, average | 94.0 MB/s | 7.83 M | 11.75 M |
| while a 1080p60 frame arrives (every second frame encoded), averaged over that frame | 188 MB/s | 15.7 M | 23.5 M |
| in an active 1080p60 line with chroma (2200 clocks = 14.8 µs: 120 luma + 240 chroma bursts) | 259 MB/s | 24.3 M | 32.4 M |

At FCLK0 = 100 MHz the last row is one burst per 4.1 clocks and one beat per 3.1 clocks
on average.

Keeping up, in simulation (`sim/fe`, pixel clock 148.5 MHz, FCLK0 100 MHz, 1920-pixel
lines with the CEA 1080p horizontal timing, i.e. the 1080p60 line rate):

- `fe_inwr` alone with entries always available and the DDR model always ready: **3.0
  clocks per 16 pixels of picture** (one luma burst and, averaged, one chroma burst), where
  a 1080p60 source delivers 16 pixels per 10.77 clocks: a factor 3.6 of margin at the line
  rate (a factor 7 for 1080p30).
- `fe_video`, 1920 × 24 (8 padding rows, as 1080 → 1088), DDR always ready: the FIFOs stay
  nearly empty during the picture and peak at 169 (luma) and 112 (chroma) of 511 entries
  while the last line's copies (3,360 1-beat bursts for 1080p) are written.
- The same with 12 padding rows, AWREADY / WREADY low 40 % of the time, B responses up
  to 30 clocks late and a 25-line vertical blanking: peaks 227 / 215 entries, no
  overflow, same bytes (with an 8-line blanking this case overflows the luma FIFO).
- Drain after the last active line against the vertical blanking (bench `drain`:
  `fe_inwr` alone, FIFO entries fed at the real rate of each timing, the mode's width and
  row padding, AWREADY / WREADY low 40 % of the time; drain = last active pixel to the
  hand-off, i.e. all copies written and all B responses in; blanking = last active pixel
  to the next frame's first active pixel):

  | mode | padding rows | drain, B 0-30 clocks | vertical blanking | margin | peak FIFO fill luma / chroma (of 511) |
  |---|---:|---:|---:|---:|---|
  | 1080p60 | 8 | 107 µs (7.2 lines) | 669 µs (45 lines) | 561 µs (84 %) | 221 / 205 |
  | 1080p50 | 8 | 106 µs (6.0 lines) | 805 µs | 699 µs (87 %) | 221 / 206 |
  | 720p60 | 0 | 0.2 µs | 672 µs (30 lines) | 671 µs | 3 / 3 |
  | 576p50 | 0 | 0.2 µs | 1,573 µs (49 lines) | 1,573 µs | 2 / 3 |
  | 480p60 | 0 | 0.4 µs | 1,435 µs (45 lines) | 1,435 µs | 2 / 3 |

  720, 576 and 480 are multiples of 16: no row is repeated and the last row's luma is
  only split into 1-beat bursts. The bench fails if a drain exceeds half the blanking or a
  FIFO reaches 511. A stress setting (B 30-60 clocks late, logged only) shows a different
  limit: with at most 8 bursts outstanding the writer is latency bound at ~6 clocks per
  burst, below the 1080p60 rate already on ordinary rows (luma FIFO fill 951 before the
  last row, i.e. an overflow with the real 511 entries); 1080p50 drains in 220 µs, the
  others in under 6 µs. If the HP port's B latency is that long, `MAXO` (bursts
  outstanding, a parameter) must be raised if the port accepts more.
- Not measured: the real S_AXI_HP port. The design needs it to accept, in an active
  1080p60 line, an address every ~4 clocks and a beat every ~3 clocks with up to 8 bursts
  outstanding; whether the PS7's HP port and DDRC keep that up with 16- and 8-byte writes
  384 B apart is a board question (see "Not verified").

#### Verification

`sim/fe/run.py` (cocotb, Icarus), builds in `build/fe/cocotb/`. All DDR contents are
compared byte for byte with the reference model `sim/fe/models/fe_model.py`.

**Reference model** (`sim/fe/check_model.py`):
- Matrix against float64 arithmetic written out from the standards' equations (not through
  the generator's matrix composition): all 12 sets, 601,068 samples each (random, grey
  ramp, range corners). Largest difference 1 LSB, in at most 761 samples of 601,068
  (0.13 %), every one within 0.01 of a rounding tie of the real value; the identity sets
  differ nowhere; grey gives Cb = Cr = 128 and black / white their codes for the RGB sets.
- RGB full → YCbCr BT.709 4:4:4 against ffmpeg / swscale (`accurate_rnd`): largest
  difference 1 LSB (236 of 49,152 samples for full-range output, 339 for limited; swscale
  has 15-bit coefficients).
- 4:2:0, padding and tiling against a plain per-pixel loop; 4:2:2 unpack on ramps.
- No independent reference for: the BT.601 → BT.709 sets beyond the float check, and the
  4:2:2 chroma interpolation beyond the ramp check (it is this document's definition).

**Benches** (46 tests in 9 benches). On the final RTL (`506c105`) all 46 pass: the block
benches `afifo` 6, `csc` 5, `ds` 4, `frame` 5, `pack` 5 in one full run whose RTL of these
blocks is unchanged since; `inwr` 9, `drain` 1, `video_ovf` 1 and `video` 10 re-run on the
final `fe_inwr`:

| bench | DUT | tests | covers |
|---|---|---:|---|
| `afifo` | `fe_afifo` (16 × 16) | 6 | order and loss-free transfer at 148.5 / 25 / 240 MHz against 100 MHz, writer pushing every clock, slow reader, `full` margin, flush on the write-side reset |
| `csc` | `fe_csc` | 5 | all 12 coefficient sets on 4:4:4, the YCbCr sets on 4:2:2; line lengths from 1 pixel, odd lengths, back-to-back lines; range corner values; marker alignment, latency 10, abort mid-line |
| `ds` | `fe_ds` | 4 | column padding and 4:2:0 for 12 sizes (odd widths / heights, 1 pixel, 1920 and 1912 wide), rounding points, markers, blanking shorter than the padding |
| `frame` | `fe_frame` | 5 | rate rule with the real 90 kHz periods (3000, 3003, 3750, 2400, 9000 → every frame; 1500, 1501, 1800, 2399, 750 → every second; `cfg_every`; PTS wrap); AVI decode for 341 field combinations against the model's table; stability, unsupported modes (interlaced, 1921 wide, 1089 high, zero) and 1920 × 1088 accepted; markers, PTS at the first pixel; short / long line, early vsync, missing lines, `disc_set` |
| `pack` | `fe_pack` | 5 | entries of whole frames in both FIFOs; FIFO full at the header, in the data, at the terminator; aborts at 8 points; frame start inside a frame; both FIFOs always carry the same frames, with equal header tags counting per frame |
| `inwr` | `fe_inwr` + DDR model | 9 | tiled layout and row padding for 8 sizes (vpad 0 / 12 / 15, one MB, 120 MBs wide) under AXI stalls; three buffers, drop, release, release of a buffer not held; hand-off queue; abort terminators; 8 kinds of framing error; SLVERR / DECERR incl. on the last burst with late B; disable and video reset mid-frame; throughput; the two FIFOs out of step by a frame in either direction (`fe_err[3]`, nothing written, resynchronised) |
| `drain` | `fe_inwr` + DDR model | 1 | drain after the last active line against the vertical blanking, 5 timings (DDR write rate section) |
| `video` | `fe_video` + mode detector + PTS counter + DDR model + encoder model | 10 | see below |
| `video_ovf` | the same with 32-entry FIFOs | 1 | WREADY low 97 %: overflow, `fe_err[1]`, no damaged frame handed over, recovery, flag cleared by `fe_enable`; short stalls (15 of every 40 µs) that end inside frames: those frames are aborted too, `fe_err` stays 2 (no framing error) |

End-to-end tests (`video`): every handed-over buffer must equal the model's bytes for
exactly one source frame; size, PTS (that of the source frame's first pixel, ± 1 tick) and
flags are checked; the encoder model fails the test if a beat lands in a buffer it holds.
- `rgb_small`: 64 × 48 DVI RGB, every frame.
- `formats_full`, `formats_limited`: ten input formats (RGB limited by Q and by CE default,
  RGB full, YCbCr 4:4:4 / 4:2:2 × BT.709 / BT.601 × limited / full, HDMI without InfoFrame)
  for each output range, sizes 64 × 32, 40 × 27, 48 × 33, 50 × 30, 38 × 21, changing on
  the fly.
- `frame_rate`: fast source halved, slow source and `fe_cfg[1]` every frame, switched on
  the fly.
- `wide_1080_timing`, `wide_backpressure`: 1920 × 24 and 1920 × 20 with the 1080p line
  timing, YCbCr 4:2:2 input (above).
- `buffers_drop_release`: encoder holding all buffers, drops, release, slow encoder.
- `mode_change_and_loss`: early vsync, short line, long first line, resolution switch
  mid-frame and back, video reset mid-frame and right after the last pixel.
- `axi_error_and_disable`: DECERR on one burst; `fe_enable` low / high between and inside
  frames.
- `unsupported`: AVI Y = 3 and a 1936-pixel-wide mode.

One whole frame at 1920 × 1080 was not simulated (2.5 M pixel clocks per frame, several
frames needed for the mode detector); 1920-wide frames of 20 to 30 lines and whole small
frames were.

**Found by the benches while building:** the row counter of `fe_frame` was not restarted
at a frame's first pixel (second and later frames never ended); `fe_inwr` accepted a frame
whose row count disagreed with its header; the model padded chroma rows from the padded
4:4:4 picture while the writer repeats the last chroma row (the model was changed: that
is now the definition); `fe_pack` counted an abort in the frame-start clock as an
overflow. Found by the end-to-end runs: after a disturbed raster `rx_mode_detect` can
report `interlaced` with otherwise equal values at two frames in a row (its vsync-position
test fires once for the disturbance and once for the return), which set `fe_err[2]`;
`fe_frame` now reports an unsupported mode only when it sees it at two judged frames in a
row (three equal modes).

**Broken variants** (`sim/fe/run.py --bugs`; parameter `BUG` of the RTL, 0 in every build):

| BUG | fault | caught by |
|---:|---|---|
| 1 | `fe_csc`: no clamp at 255 | `csc` |
| 2 | `fe_csc`: 4:2:2 odd pixels not interpolated | `csc` |
| 3 | `fe_csc`: second matrix input one clock early | `csc` |
| 4 | `fe_ds`: 2 × 2 mean rounds with + 1 | `ds`; `video` (`rgb_small`) |
| 5 | `fe_ds`: no chroma row for an even last row | `ds` |
| 6 | `fe_pack`: bytes of a luma beat reversed | `pack` |
| 7 | `fe_pack`: a data entry lost to a full FIFO does not abort the frame | `video_ovf` |
| 8 | `fe_afifo`: `full` without margin | `afifo` |
| 9 | `fe_afifo`: no flush on the write-side reset | `afifo` |
| 10 | `fe_inwr`: last row not repeated | `inwr`; `video` (`wide_backpressure`) |
| 11 | `fe_inwr`: Cr at the wrong offset | `inwr`; `video` (`rgb_small`) |
| 12 | `fe_inwr`: hand-off without waiting for the B responses | `inwr` |
| 13 | `fe_inwr`: buffer of an abandoned frame not freed | `inwr` |
| 14 | `fe_inwr`: no `frm_flags[0]` after a drop | `inwr` |
| 15 | `fe_frame`: every frame of a 60 fps source | `frame`; `video` (`frame_rate`) |
| 16 | `fe_frame`: line length not checked | `frame`; `video` (`mode_change_and_loss`) |
| 17 | `fe_frame`: PTS taken at vsync | `frame` |
| 18 | `fe_frame`: RGB default range ignores the VIC | `frame` |
| 19 | `fe_inwr`: header tags of the two FIFOs not compared (`fe_err[3]`) | `inwr` (`fifo_desync`) |

All 24 runs (19 faults, five of them also end to end) failed their bench as required on
the final RTL (the eight `fe_inwr` runs after its last change, the other 16 in a full
`--bugs` run with the other blocks' final RTL). BUG 7 had stopped being caught after the area pass:
with the fault, the frames that lost an entry were still cut by the next frame start,
because the 97 % stall lasted past their end; the short-stall phase of `video_ovf` now
catches it (`fe_err` 10 instead of 2). BUG 17 now means "PTS one tick early".

#### Area and depth (yosys only), final

`rtl/fe/syn.sh` (`synth_xilinx -flatten -abc9`, each block alone, as `rtl/top/blk_syn.sh`),
yosys 0.71. Depth = longest combinational path in cells (`ltp` after deleting flip-flops,
RAMs and DSPs; LUT, CARRY4 and MUXF count one each). "First" is the first version (commit
`a9aab49`), "area pass" commit `9e5d020`, "final" commit `506c105`. LUT
counts LUT1-6 only; LUT-RAM is separate (flat: 9 RAM32M for the hand-off queue = 36 LUT
sites, 31 SRL16E = 67 in all). Flat results vary by ~±10 LUT with unrelated small changes
(ABC); per-block numbers are steadier.

| block | LUT first → area pass → final | FF first → area pass → final | RAMB36 eq. | DSP | depth first → area pass → final |
|---|---|---|---|---:|---|
| `fe_frame` | 207 → 141 → 141 | 261 → 233 → 233 | 0 | 0 | 11 → 6 → 6 |
| `fe_csc` | 223 → 110 → 110 | 249 → 376 → 376 | 0 → 0.5 | 9 | 7 → 7 → 7 |
| `fe_ds` | 93 | 113 | 0.5 | 0 | 6 |
| `fe_pack` | 301 → 102 → 106 | 382 → 194 → 196 | 0 | 0 | 5 → 5 → 5 |
| `fe_afifo` (each of two) | 80 → 82 → 77 | 103 → 103 → 93 | 1.0 | 0 | 6 → 6 → 6 |
| `fe_inwr` | 675 → 405 → 403 | 803 → 220 → 231 | 0 | 0 | 12 → 12 → 10 |
| **`fe_video`, flat** | **1,729 → 1,106 → 1,116** | **2,117 → 1,445 → 1,438** | **2.5 → 3.0 → 3.0** | **9** | 12 → 12 → 10 |
| A5 budget (colour converter + input-frame writer, with allowance) | ~860 | ~890 | 2.5 | 9 | |

Depth per clock domain (final; the only combinational paths between blocks are `fe_pack`
↔ FIFO write sides and FIFO read sides ↔ `fe_inwr`, measured by the wrappers in
`syn.sh`):
- pixel clock: `fe_frame` 6, `fe_csc` 7, `fe_ds` 6, `fe_dom_px` (`fe_pack` + both FIFO
  write sides) 8.
- FCLK0: `fe_dom_ps` (both FIFO read sides + `fe_inwr`) 9, flat `fe_video` 10 (was 12):
  the longest path is `vpad` → last-copy compare (`c_rep == vpad / 2`) → step
  multiplexer → 23-bit address adder (5 CARRY4) → register. The two 12-level paths of the
  area pass are gone: `h_mbw - 1` → end-of-line compare (now MB counters count down and
  the end-of-line flag is a register) and `16 · vpad` subtractions as carry chains (now
  four small per-frame registers set at the frame open).
- `frm_*` to the encoder half: one LUT-RAM read (RAM32M, address = the registered queue
  read pointer) and no further logic in `fe_video`; `frm_valid` is one LUT (pointer
  compare). Not registered again: one level, the consumer's logic comes after it.
- Cell counts, not timing; no place and route was run.

Steps after the area pass (per block; flat numbers by synthesis run):
1. `fe_err[3]` restored as a header-tag check (`fe_pack` +4 LUT, +2 FF; `fe_inwr` +3
   LUT, counted with step 2: 405 → 408 LUT, 220 → 214 FF, depth 12 → 10).
2. MB column / row counters count down, end-of-line registered (in the 408 above).
3. `fe_afifo` read side compares Gray pointers: 82 → 77 LUT, 103 → 93 FF each; flat
   1,106 → 1,096 LUT (flat depth still 11 then, the `vpad` path).
4. Last-row steps from four per-frame registers (+17 FF): `fe_inwr` 408 → 403 LUT, FCLK0
   domain 10 → 9, flat depth 11 → 10; flat LUT 1,096 → 1,116 in that run (a table
   version without registers gave 1,118 / depth 10, a 17-bit table version 1,128 / 9).
   The flat increase is not in `fe_inwr`'s own count; it is ABC's mapping of the whole.
- The DDR write rate is unchanged: `fe_inwr` alone needs 11,643 clocks for 1920 × 32
  (3.03 clocks per 16 pixels; 11,644 before), and the drain table above is identical
  before and after.
- Not done (rated medium risk in `HANDOVER.md`, or a behaviour change): sharing one
  address adder between the streams, the `fe_pack` header mux, DSP-register absorption in
  `fe_csc`, the 4:2:2 interpolation in the DSP pre-adder, comparing fewer mode bits in
  `fe_frame` (a blanking-only change, e.g. 1080p60 → 1080p50, would no longer count as a
  mode change).

#### Changes outside `rtl/fe/`, `sim/fe/`

None by this task. Requested and done by the encoder half in `hdmi_audio` /
`hdmi_rx_board`: the output `vid_avi[20:0]`; `pts_gray[32:0]` was already exported by its
`CAPTURE = 2` work. `docs/frontend-interface.md` was updated by the orchestrator with
`fe_err[3]` and the `fe_enable = 0` rule.

#### For the encoder half / the top

- Tie off on the HP port: AWSIZE = 3, AWBURST = INCR (01), AWLOCK = 0, AWID = WID = 0,
  no read channels. AWPROT[1] must be 0 (secure), as for the audio ring.
- VUI: `chroma_sample_loc_type_top_field = chroma_sample_loc_type_bottom_field = 1`.
- Constraints: the two clocks are asynchronous; the crossings are the Gray pointers of
  the two `fe_afifo`, `sync_bits` (`fe_cfg[1:0]`, `unsup`, the overflow toggle, the
  stretched video reset) and `pts_sync`. `fe_cfg[1:0]` should only change with
  `fe_enable` low or between frames (a change of `fe_cfg[0]` is treated like a format
  change: one frame skipped, the next flagged).
- A frame is handed over once the padding rows have drained: for 1080p about 7 line
  times after its last active line with a stalling DDR port (bench `drain`, write rate
  section), well inside the 45-line blanking.

#### Not verified

- Anything on hardware; place and route; timing (yosys cell depth only).
- The S_AXI_HP port's acceptance rate for this burst pattern (above), and the DDR write
  bandwidth together with the encoder's own traffic.
- A whole 1920 × 1080 frame in simulation; pixel clocks other than 148.5 MHz end to end
  (`fe_afifo` alone ran at 25 and 240 MHz).
- `fe_video` behind the real `hdmi_rx_board` receive chain (TMDS decode, island decoder
  delivering `vid_avi`): the bench drives the tap and `vid_avi` directly; only
  `rx_mode_detect` and `pts90k` are the real modules.
- Clock-domain crossings under real asynchronous timing (the simulation has ideal
  clocks: no metastability, no skew between Gray bits).
- The video reset while the pixel clock is stopped (the bench keeps the clock running).
- BT.2020 and 4:2:0 input (flagged or treated as BT.709, not converted); deep colour
  other than 4:2:2's 12 bits (the tap is 8 bits per channel).
- Sources of 75 fps and more are halved like 60 fps ones (no 1/3, 1/4 rule).
- yosys inferred the nine DSP48E1; that nextpnr-xilinx packs and routes them with these
  register settings is the A5 assumption, untested here.

### Encoder half: results (draft for 07-results.md)

2026-12-12. Simulation and per-block synthesis only: nothing was placed, routed or run on
the board. Interface: [docs/encoder-interface.md](../encoder-interface.md) (version 2),
boundary to the video half: [docs/frontend-interface.md](../frontend-interface.md).

#### What was built
| Module | Clock | What |
|---|---|---|
| `rtl/enc/enc_top.v` | both | the encoder half: everything below around `h264_core` (default parameters, unchanged) |
| `enc_regs.v`, `enc_regif.v` | FCLK0 | GP0 registers at 0x43C10000, frame slot to the video half (`frm_*` / `rel_*` / `fe_enable`), counters, FCLK0 side of the crossings; AXI slave with a two-clock read so the index RAM can sit behind it |
| `enc_seq.v` | core | sequencer: IDR decision, `frame_num`, `idr_pic_id`, QP latch, ping-pong, index entry, errors, soft reset with AXI drain |
| `enc_feeder.v` | core | MB-tiled input frame → `pix_*` (3 bursts of 16 beats per MB, two-beat buffer, abort drain) |
| `enc_axird.v` | core | request/data → AXI3 read bursts (reference refill; also inside the feeder) |
| `enc_axiwr.v` | core | request/data → AXI3 write bursts (reconstruction), strobe-less completion at a soft reset |
| `enc_nalwr.v` | core | NAL words → DDR ring (cap_audio's burst scheme), flow control against RD_PTR, oversize-frame guard |
| `enc_idxram.v` | both | index, 32 entries × 16 words, dual-clock RAMB18 |
| `enc_cdc.v` | both | `enc_sync` (2 flops), `enc_cdc_bus` (hold + toggle handshake) |
| `rtl/ps7/ps7_mode_a.v` | – | PS7 with GP0, HP0–3, IRQF2P[1:0]; GP0 split; audio capture engine as in `ps7_capture` |
| `rtl/top/mode_a_top.v` | – | `hdmi_rx_board` (CAPTURE = 2) + `ps7_mode_a` + `fe_video` + `enc_top` |

Decisions (implementation level):
- **HP ports:** HP0 audio ring (FCLK0, as before); HP1 input-frame writes (FCLK0, video
  half); HP2 on the core clock: NAL ring writes + reference refill reads; HP3 on the core
  clock: reconstruction writes + input-frame reads. Each stream has a channel set of its
  own, so there is no arbitration, no AXI ID routing, and a stalled stream cannot block
  another one (in particular the NAL writer and the reconstruction writer do not share a
  W channel: a core stalled on the ring could otherwise leave a reconstruction burst open
  in front of the NAL data).
- **DDR:** reference frames 0x0A800000 and 0x0AC00000 (4 MiB each), NAL ring 0x0B000000
  (16 MiB), input frames 0x0E000000 + i × 4 MiB (i = 0–2). Registers IN_BASE, REF_BASE;
  `sw/pump/netmem.h`, `sw/pump/README.md`.
- **Crossings:** configuration registers are copied by the sequencer during the soft reset;
  NEXT and RD_PTR through `enc_cdc_bus`; one frame at a time through a toggle handshake with
  the fields held in FCLK0; index pointers in Gray code; WR_PTR and the counters updated in
  FCLK0 at the frame acknowledge. No dual-clock FIFO in the data path (the AXI masters run
  on the core clock).
- **Soft reset:** the core is held in reset while the masters drain: read data discarded
  until every issued burst has returned, an open reconstruction burst completed with
  strobe-less beats, issued NAL bursts completed. A W beat that is already on the channel
  is kept until it is taken (the core's reset waits for it).
- **`fe_enable`** = (enable or a frame held by the encoder) and not resetting.
- **`dropped` in the index entry** counts `drop_pulse` since the previous flagged frame was
  taken, so a drop between a flagged frame's capture and its hand-over is counted on that
  frame instead of the next flagged one; the sum over the entries is exact.
- `hdmi_rx_board` gained `CAPTURE = 2` and `vid_avi` (fe1159d).

#### Benches (`sim/enc/run.py`, cocotb + Icarus)
| Bench | Tests | Covers |
|---|---:|---|
| `feeder` | 4 | tile bytes → pix beats, sof / eol, random pix_ready and AXI stalls, ≤ 6 bursts outstanding, aborts with frozen R channel (drain, next frame exact), read error |
| `refstore` | 4 | reads of 1–64 beats with up to 4 requests open (data order, rd_last, burst split), writes, flush with reads outstanding and a half-sent write, error responses |
| `nalwr`, `nalwr_bram` | 6 each | frames of 0–700 bytes through an 8 KiB ring (wraps), flow control with a late PS (nothing overwritten), frame larger than the ring, close without nal_last, AXI error per frame, stop / clr with frozen B |
| `cdc` | 3 | `enc_cdc_bus` at three clock ratios: never a value the source did not have, in order, reaches the last value (RTL simulation: no metastability model) |
| `enc_stub` | 9 | `enc_top` on a behavioural core stand-in with a sequencer model: every register (reset values, RW, RO, aliasing, burst → SLVERR), Start / per-frame / Stop / Reset sequences of the interface document, IDR causes, QP latch, frame_num wrap, watchdog abort → error entry → IDR, index full (32) → input drops and their accounting, ring full (STATUS[5]), 24 soft resets at random points (also with frozen AXI responses and a hung core), AXI error on each of the four channels, bad frame sizes, frame larger than the ring, buffer release in every path |
| `enc_core` | 4 | `enc_top` with the real `h264_core`, see below |
| `core_ref` | 1 | `h264_core` stand-alone on `enc_core`'s frames: the same NALs |
| `pl` | 2 | real `fe_video` + `enc_top`: video on the tap → index, see below |

The PS model in these benches (`sim/enc/enctb.py`) does what `sw/pump/venc_pl.c` does
(start, enable with reset, get / pop / release, NEXT); the pump's C code itself was not run
against the simulated registers.

##### End to end with the real core (`enc_core`)
`enc_top` with the real `h264_core` under Icarus; the bench writes source frames MB-tiled
into the DDR model and hands them over as the video half does; the PS model reads the index
and the ring. FCLK0 10 ns, core clock 13.954 ns, random stalls and latency on all four AXI
channels. Reference: the model encoder of the core benches (`sim/h264/models`), which the
stand-alone core is checked against in `sim/h264`. The model's motion search follows the
core instance's parameters (`ODD_MV`, `ME_RING`, `ME_COARSE`, read from `dut.core` /
`dut.enc.core` with `pseq.odd_of` / `pseq.coarse_of`, as `sim/h264/test_core.py` does;
`test_enc_core.me_of`), with one coarse-search state per `Seq`, i.e. per core reset. A
frame the core drops (e3) resets that state too (the one-cycle pipeline reset `prst` of
h264_core.v resets p_s1 and its p_coarse.v: gmv, vote, probe counters): the model starts a
new state there, and `core_ref` resets the stand-alone core before the frame after a drop
(the dump marks it, `after_drop`).

| Test | Frames | Result |
|---|---|---|
| `e1_ip_64x48` | 4 × 3 MBs, 9 frames, IDR every 6 (IDR, 5 P, IDR, 2 P), pan, QP 20–38 changing every frame through NEXT | every NAL from the ring == the model's, byte for byte (537–1,283 bytes; 143–181 cycles/MB); index fields right; reconstruction in the DDR reference frame == the model's; **ffmpeg decodes SPS/PPS + the 9 NALs (7,337 bytes) silently to the reconstruction read from DDR** |
| `e2_qcif` | 176 × 144 (11 × 9 MBs), IDR + 2 P, moving object, QP 27, PTS above 2^32 | as above: 10,203 / 394 / 483 bytes, 86 and 89 of 99 MBs P_Skip, 123–130 cycles/MB; ffmpeg decode (11,105 bytes) == reconstruction |
| `e3_stall_abort` | 4 × 3 MBs, WD_LIMIT 3000: IDR, P, P, then a P picture whose reference reads are held back | the core's watchdog drops the frame after 3,254 cycles; no entry while reads are outstanding; then an error entry (4 NAL bytes, IDX_INFO[2]), ABORTS = 1, the next frame an IDR, then P; six buffers released in order; ffmpeg decodes the 5 good frames to the reconstruction |
| `e4_reset_queue` | 3 × 2 MBs: IDR, P; soft reset in the middle of the next P picture; Start; three frames queued at once, one more | AXI idle after the reset; after it IDR (idr_pic_id 0), P, P, P exact, back to back; both parts decode to the reconstruction |

`core_ref`: `h264_core` alone (the `sim/h264/test_core.py` harness: pixel beats from the
picture, `refmem.py` on the 4.2 channels; a reset before every sequence) on the same 23 frames
(35 with `pl`'s): **every slice NAL is
byte-identical to the one read from `enc_top`'s NAL ring.**

Runs: `enc_core` 4/4 (two runs: e1 + e2, then e3 + e4 after a bench fix in e3: the bench
held the reference reads for ever, so the entry, which waits for the open reads, never
came; the RTL was not changed), `core_ref` 1/1.

After the motion-search defaults (`ODD_MV = 1`, `ME_RING = 2`, `ME_COARSE = 1`, merge
f73c389) the benches still compared against the model with the even search (`enc_core` 1/4,
`core_ref` 0/1, `pl` p2 failing); with the model following the core's parameters (a8fa4b3,
e104572):
`enc_core` 4/4 (build/enc/fix4_enc_core.log), `pl` 2/2 (fix2_pl.log), `core_ref` 1/1 on
both benches' 35 frames (fix4_core_ref.log), fast 32/32 (fix1_fast.log), broken 19/19
(fix1_broken.log; fast and broken use none of the changed files). `pl` ran at a8fa4b3; e104572
changes only the dropped-frame path, which `pl` does not use. The sizes above are from that run.

**Frame size with the new defaults (e1 f1: 669 → 1,127 bytes at QP 26).** A property of the
search pattern on this content, not a bug. The model encoder on e1's frames (bytes per
frame; ffmpeg decodes each model stream to the model's reconstruction):

| search | f0 (I) | f1 | f2 | f3 | f4–f6 | f7 | f8 | total |
|---|---:|---:|---:|---:|---|---:|---:|---:|
| even (old) | 866 | 669 | 387 | 1,122 | 552, 559, 578 | 1,058 | 537 | 6,328 |
| odd c1c2 | 866 | 1,127 | 754 | 1,283 | 552, 558, 578 | 1,252 | 537 | 7,507 |
| odd c1c2 + coarse (default, = RTL) | 866 | 1,127 | 754 | 1,283 | 552, 558, 578 | 1,058 | 537 | 7,313 |

e1 pans by (2, −2) per frame, a pure diagonal of length 2. The even ring (step 2) contains
(−2, 2); c1c2 (one pass over the four ±1 and four ±2 points on the axes) has no diagonal.
In the first P picture after an IDR every candidate is (0, 0), so the true MV is out of
reach: in f1 all 12 MBs go intra (MB (1, 1): best inter (−2, 0) at cost 181,742,
intra cheaper), and no neighbour MV can carry it on. Coarse search adds nothing in f1 (no
gmv after an IDR, and 12 MBs see only 12 probe positions of 2,145) and repairs f7 (gmv
from f5). The same model with other motion: pan (2, 0) 4 × 3: all three equal (4,454
bytes); pan (1, −1) 4 × 3: even 10,193, odd 6,887, odd + coarse 7,063; pan (2, −2) at
11 × 9 MBs: 29,360 / 29,460 / 29,460 (+0.3 %; the larger picture propagates the MV);
moving object 11 × 9: 14,877 / 14,935 / 14,935. So the +68 % is limited to a tiny picture
with a diagonal step-2 pan, the case that c1c2 cannot reach. The RTL gives the model's bytes
for all of these frames (enc_core e1), and ffmpeg decodes its stream to the reconstruction
in DDR. Scripts: build/enc/bits/bits.py, bits2.py.

##### Whole PL (`pl`)
`sim/enc/test_pl.py`, top `sim/enc/tb/pl_tb.v`: the real `fe_video` (rtl/fe from a `git
archive` snapshot of 15ff214, `ENC_FE_ROOT=build/enc/fe_head`) and the real `enc_top` with
`h264_core`, wired as in `mode_a_top`. **Not in it: `hdmi_rx_board` and the PS7**: the bench
drives `vid_tap`, `vid_avi` and the clocks directly (sim/fe's video source) and plays the
PS on GP0 and the HP ports' DDR. 64 × 48 RGB frames (4 × 3 MBs), pixel clock 148.5 MHz,
FCLK0 100 MHz, core clock 71.67 MHz, random AXI stalls. Each entry is checked against the
handed-over frame (PTS, order), the tiles in DDR against sim/fe's conversion model, the NAL
against the model encoder, the reference in DDR against the model's reconstruction, and the
whole stream with ffmpeg; at the end FRAMES, DROP_IN, SIZE, ABORTS = AXI_ERR = 0, one
release per handed-over frame, the AXI ports idle.

| test | source frames | coded (source index, IDR, dropped before) | dropped | ffmpeg |
|---|---:|---|---:|---|
| `p1_rgb_dvi` (slow source) | 6 | 3, IDR; 4, P; 5, P | 0 | 3 frames, 1,826 bytes == reconstruction |
| `p2_fast_source` | 14 | 3 IDR, 4–8 P, 9 IDR (period 6), 10 P, 13 IDR (dropped before = 2) | 2 (11, 12) | 9 frames, 6,879 bytes == reconstruction |

Run `build/enc/pl9.log`: 2/2 pass (341 s wall), with the area changes below. Again 2/2
with the new motion-search defaults (build/enc/fix2_pl.log, model following the core).
- Source frames 0–2 are not handed over in either test (the first frames arrive while the
  bench is still starting the encoder and the video half locks onto the timing); the bench
  requires every frame from the first handed-over one (p1). Not investigated further.
- p2: the encoder alone is faster than this source (≈ 30 µs per frame against 65 µs), so
  the bench makes it wait: RING_SIZE = 4 KiB and the PS reads nothing until the video half
  has dropped two frames. The core's bounded-liveness checkers (rtl/h264/sim) report the
  long NAL stall that a full ring causes (their bounds assume no long output stall); p2
  subtracts their counts from `sim_n_err`, every other checker must stay at 0.
- Bench fixes on the way (no RTL change): the end of a run waited in `tb.get` for an entry
  that never came when the source's front porch outlasted the last encode (pl3.log: timeout);
  p2 as first written produced no drops.
- The `0 ps: ... ERROR: ... is X or Z` lines at the start of every run with the real core
  come from rtl/h264's checkers sampling before `rst` is driven; they are cleared by the
  reset (`n_err` = 0) and do not count.

##### Broken variants (`sim/enc/broken.py`)
19 deliberately broken variants (`ifdef ENC_BUG_*` in rtl/enc), each must fail its bench;
**all 19 are caught**:

| Variant | Bench | Broken |
|---|---|---|
| FEED_EOL, FEED_SWAP, FEED_FLUSH | feeder | pix_eol on every MB; halves of a beat swapped; abort without draining the read bursts |
| RD_LAST | refstore | rd_last on every burst |
| WR_FLUSH, WR_STRB | refstore | flush leaves the open burst unfinished; flush beats written with full strobes |
| NAL_SPACE, NAL_FDONE, NAL_128 | nalwr | no flow control against RD_PTR; f_done before the B responses; bursts crossing 128 bytes |
| CDC_LOSE | cdc | a change during a transfer is lost |
| SEQ_NOIDR, SEQ_FN, SEQ_PP, SEQ_QP | enc_stub | no IDR after a dropped frame; frame_num not 0 at an IDR; no ping-pong; QP taken at the previous frame's end |
| RST_NODRAIN, IDX_FULL | enc_stub | soft reset not waiting for the AXI masters; index pushed when full |
| REGS_POP, REL, FE_EN | enc_stub | IDX_POP on an empty index; no release of a frame that is not coded; fe_enable falling while the encoder holds a buffer |

(FE_EN was missed in the first run: the bench looked at fe_enable one clock too early; the
bench was fixed and the variant is caught.) Found by the benches in the real RTL while
writing it: a W beat on the reconstruction channel changed its strobes when the flush
began (now held until taken); `enc_cdc_bus` was cleared at the soft reset and then kept
the reset QP (the clear was removed); the reset counter in `enc_seq` started from X.

#### Synthesis (yosys `synth_xilinx -flatten -abc9`, `rtl/top/blk_syn.sh`, no P&R)
| Block | LUT | FF | CARRY4 | LUT-RAM eq. | RAMB36 eq. | A5 sketch LUT / FF (+ allowance) |
|---|---:|---:|---:|---:|---:|---|
| `enc_feeder` (with its `enc_axird`) | 218 | 278 | 32 | 0 | 0 | 192 / 291 (+ 50) |
| `enc_axird` (reference reads) | 91 | 89 | 16 | 0 | 0 | 164 / 246 (+ 56) for both |
| `enc_axiwr` (reconstruction writes) | 102 | 88 | 19 | 0 | 0 | |
| `enc_nalwr` | 371 (was 426) | 335 | 96 | 8 | 1.0 | 568 / 417 (+ 82), with the index RAM |
| `enc_regs` | 468 (was 659) | 736 | 46 | 0 | 0 | 460 / 670 (+ 130) for both |
| `enc_seq` | 278 (was 316) | 331 | 26 | 0 | 0 | |
| **`enc_top`** (`h264_core` as a black box) | **1,513** (was 1,805) | **1,929** | 230 | 8 | **1.5** | 1,384 / 1,624 (+ 318) = 1,702; brief: ≈ 1,550 LUT, 1.5 RAMB36 |

- BRAM as budgeted (NAL data FIFO 512 × 64 = 1 RAMB36, index 512 × 32 = 1 RAMB18).
- Area pass (2026-12-13): yosys built a LUT per bit for registers with two synchronous
  clears (the hard reset and the soft reset's clearing step, or a frame's open) plus a
  load or an increment. Written with one clear signal each, the clear goes to the
  flip-flops' R pin:

  | step | enc_top LUT |
  |---|---:|
  | before | 1,805 |
  | enc_regs: FRAMES, DROP_IN, ABORTS, AXI_ERR, WR_PTR, RD_PTR; enc_regif read data | 1,608 (−197) |
  | enc_seq: WR_PTR | 1,578 (−30) |
  | enc_nalwr: allocation count, frame start, frame length | 1,513 (−65; blk_syn.sh) |

  Flip-flops, behaviour and the register interface are unchanged (fast benches 32/32,
  broken variants 19/19, `enc_core`, `pl` 2/2 after it). Now 2 % below the ≈ 1,550 budget.
  Tried and dropped: the read multiplexer as MUXF7 / MUXF8 trees (−31 LUT net of the
  feed-through LUTs nextpnr would add, with primitives in the RTL), read-back of the RW
  configuration registers from the index block RAM (removing those 7 sources from the
  multiplexer saves only 49 LUT, less the write path). The read multiplexer is still the
  largest part of `enc_regs` (≈ 340 LUT).
- Whole top: `FE_ROOT=build/enc/fe_head STAGE=synth TOP=mode_a_top rtl/top/area.sh`
  (yosys only, no nextpnr; rtl/h264 dbf8ce8, rtl/fe 15ff214 snapshot, rtl/enc 4e871c9;
  812 s; `build/mode_a_top/synth.stat`, `top.json`). Synthesises without errors.

  | yosys cells | `mode_a_top` (real halves) | A6 draft top `FE_STANDIN=1` (`build/mode_a_fe1`) |
  |---|---:|---:|
  | LUT1–6 | 34,725 | 34,446 |
  | INV (separate cells) | 959 | 910 |
  | flip-flops | 30,489 | 31,709 |
  | CARRY4 | 3,681 | 3,574 |
  | LUT-RAM / SRL, LUT eq. | 2,032 | 1,968 |
  | RAMB36 eq. (RAMB36 + RAMB18 / 2) | 64.0 (61 + 6) | 63.5 (61 + 5) |
  | DSP48E1 | 34 | 34 |
  | MUXF7 / MUXF8 | 48 / 5 | 42 / 1 |

  The two differ in rtl/h264 as well (A6: 74b7bb5), so the difference is not the front
  end's alone. A6's LUT-position bound (40,316 upper with the stand-in) comes from nextpnr's
  pack step, which was not run here (no nextpnr), so there is no position figure for the
  real top. Yosys reports 64 "multiple conflicting drivers" warnings for
  `b.aud.a.dec.ecc.i` (rtl/hdmi audio); the A6 synthesis has the same 64.
- Logic depth (`rtl/enc/syn/depth.py` on the mapped netlist with flip-flops, block RAM and
  the core as end points; LUT levels count LUTs and LUT-RAM reads, not MUXF / CARRY4):
  FCLK0 (`aclk`) 10 LUT levels (index write pointer synchroniser -> Gray to binary ->
  entries waiting -> read multiplexer -> read data), core clock 9 LUT levels (recon
  writer burst counter -> clock enable); counting every cell as `ltp` does, the core clock's
  longest is 20 cells (3 LUT + carry chain, `enc_nalwr`). Nothing above ~12 LUT levels, so
  nothing was pipelined. Paths to `h264_core`'s inputs: at most 5 LUT levels.

#### Not verified / open
- Nothing on the board: S_AXI_HP2 / HP3 on a fabric clock, four HP ports at once,
  IRQF2P[1], the AFI's behaviour with W beats leading AW and with strobe-less beats.
- No timing: neither synthesis of the whole top nor P&R; no clock constraints written
  (`rtl/top/pynq_z1_mode_a.xdc` lists the domains and crossings).
- Metastability: the crossings are checked by construction and in RTL simulation only.
- The hard reset (`rst`, from the MMCM lock) does not drain AXI; it is for configuration
  time only. If only one of the two domains is hard-reset, a soft reset is needed.
- 1080p-size frames were not simulated in `enc_top` (largest: 176 × 144); the feeder was
  run at 120 MBs wide and 68 MBs high separately.
- `hdmi_rx_board` in front of the tap is not in the whole-PL bench.
- `rtl/enc/syn/h264_core_bb.v` is a copy of the core's port list and must follow it.

### Capture clocks: HDMI receive timing fix (2026-12-13)

The first routes with correct clock targets (fork 4af8fe5) showed the capture logic short
on its own: capture alone (`cap_modea_top`, region `b.`, patience 8, seed 1) routed
`clk_px` 145.48–147.12 and `clk_sys` 112.69–129.84 MHz against 148.5 / 125 (large
route-to-route variance). Fixes (0b166b8, a66e016), function-preserving:
- `rx_lane_align`: the eye-map search reads its LUT-RAM one clock ahead (separate read
  address) into a register; outputs identical on every clock, no latency change; the
  passthrough data path is untouched. Lane-align equivalence bench seeds 1–8, 0
  mismatches; an off-by-one mutant is caught.
- `edid_proxy`: the carry-chain "fits" compares became constant compares; the
  standard-timing threshold and two `b1s` tests are registered in an existing wait clock.
  `edid_proxy` 10/10; a one-clock-late mutant is caught.
- Full suites on a66e016: `sim/hdmi` 17/17 benches (37/37 tests), `sim/capture` 6/6
  (24/24). Area +18 LUT, +41 FF.

| capture alone, routed | `clk_px` | `clk_sys` |
|---|---:|---:|
| before | 147.12 | 129.84 |
| after | 160.28 (165.07 in the run before the last change) | 128.58 (130.34) |

- `clk_sys` passes 125 but not the ~131 MHz margin target. Its limiter is now the
  `edid_proxy` main state machine's next-state logic (`mst`, ~10 LUT levels, 2.3 ns logic
  / 5.5 ns routing): a restructure, not done.
- A small top with the capture logic plus `fe_video` (region on `b.` only;
  `build/capfix/fe/cap_fe_top.v`) routed `clk_px` **136.65 MHz**: the worst path is in
  `fe_frame` (`sel_req` → select compare / `ok` decision, ~9 LUT levels → a set/reset pin,
  1.83 ns logic, 5.49 ns routing), with `fe` placed outside the region, x 77–103. cp16's
  region jobs put `fe.` in the capture region too; if `fe_frame` still fails there,
  pipeline its `ok` decision (one clock at the frame decision, bench changes).
- Package cp16 (`rtl/h264/eval/handoff/make_cp16.sh`, netlist `build/mode_a_top_m2`,
  master a66e016) carries these fixes.

### Capture clocks: video half on the pixel clock (2026-12-13)

A small top with the capture logic plus `fe_video` (`build/fefix/`, `cap_fe_top`) routed
`clk_px` 136.65 MHz. Two function-preserving fixes in `rtl/fe/` (c04eb81, 6db156f):
- `fe_frame`: the frame decision `ok` is now `ok_r && csc_ready`, with `ok_r` registered
  one clock before the first pixel from terms that are stable in that clock (plus a
  registered copy of `cfg_full`). Only a mode / InfoFrame / `cfg_full` change landing in
  exactly that clock is taken one clock later; stream and `frm_*` timing unchanged.
- `fe_video`: a second copy of the video reset (`vrst_f`, same sequence) drives only the
  two FIFO write sides.
- Benches: full `sim/fe` suite 46/46, all 24 broken variants caught; no bench adjusted.
  Area +19 LUT, +3 FF on the small top.

| `cap_fe_top`, routed, seed 1 | `clk_px` | `clk_sys` | FCLK0 |
|---|---:|---:|---:|
| before, region on `b.` only | 136.65 | 131.54 | 127.75 |
| c04eb81, region on `b.` only | 139.94 | 120.44 | 125.68 |
| c04eb81, `b.` and `fe.` in the region | 139.96 | 127.19 | 126.57 |
| 6db156f, `b.` and `fe.` in the region | **152.56** | 123.47 | 114.86 |

- `clk_px` passes with ~3 % margin; the next worst paths are in `rtl/hdmi`
  (`rx_lane_align.v:45`, 6.55 ns, 5.3 ns routing; `hdmi_pkt_parse.v:319` with `fe`
  outside the region).
- `clk_sys` and FCLK0 move by up to 11 MHz between runs without logic changes in their
  domains: placement variation. `clk_sys` sits at 120–131 against 125; its limiter is the
  `edid_proxy` main state machine.
- Host packages on these netlists: cp17 (c04eb81; stopped before a placement finished)
  and **cp18** (6db156f, `build/mode_a_top_m4`), running on the host.

### Capture clocks: EDID proxy state machine (2026-12-13)

`clk_sys`'s limiter was `edid_proxy`'s binary 5-bit main state machine (yosys does not recode
a state register with an init value, so every state test was 4–5 LUT levels feeding most
clock enables). b1329ab makes it one-hot (24 bits), same transitions in the same clocks;
`edid_proxy` 10/10 (a wrong-transition mutant fails 5/10), `sim/hdmi` 17/17, `sim/capture`
6/6; −68 LUT, +19 FF on the test top.

| `cap_fe_top`, `b.` + `fe.` in the region | `clk_sys` | `clk_px` | FCLK0 |
|---|---:|---:|---:|
| before, seed 1 / 2 | 123.47 / 100.89 | 152.56 / 146.39 | 114.86 / 126.31 |
| after, seed 1 / 2 | **143.23 / 142.09** | 153.70 / 130.51 | 114.03 / 100.68 |

`clk_px` fails on seed 2 before and after (limiter after: `hdmi_pkt_parse` `step[2]`, 1.78 ns
logic, 5.88 ns routing): placement-dependent. Package cp19 (5b32de4, `build/mode_a_top_m5`)
carries this fix.

### Capture clocks: packet parser, PTS decode, fe_frame; wider region (2026-12-13)

- 6458d20 `hdmi_pkt_parse`: InfoFrame checksum without a `step` compare or adder in front of
  the decision (registered length flag, verdict at step 28 from the registered sum, copies
  a clock later), registered `st3`, `pbs` shifts without a busy enable, ACR `rs` one-hot,
  `ref_khz * 125` in a register. Parser alone: LUT 1132 → 1067, FF 2336 → 2396.
- ec8d015 `pts_sync`: Gray → binary in two registered stages (the single stage had become
  a ~9-LUT prefix chain; abc still chains up to 5 LUT2 in the flattened netlist). Lag 4–5.
- b554511 `fe_frame`: `take` registered, position counters off `capn`, registered line-end
  test (the `cfg_every` → `hcnt` reset path).

| `cap_fe_top` route | `clk_px` | `clk_sys` | FCLK0 | limiter `clk_px` |
|---|---:|---:|---:|---|
| 6458d20, region 128, seed 1, 100 MHz | 132.07 | 124.07 | 103.19 | `fe.spts` (pts_sync) |
| ec8d015 + 6458d20, region 110, seed 2, 90.91 | 137.91 | 145.14 | 106.51 | `fe.cfg_v` → `hcnt` reset |
| b554511, region 110, seed 2, 90.91 | 148.81 | 132.31 | 97.07 | `lane_locked` → deskew reset |
| b554511, region 110, seed 1, 90.91 | **157.26** | 142.19 | 109.34 | `fe.ds.lbq` (BRAM out) |

b554511 at region 110 and FCLK0 90.91 is the first netlist to pass all clocks on two seeds.
Placer / router per route (HeAP legal / spread at the last iteration; router iterations,
the last ones' overuse):
- ec8d015 + 6458d20, seed 2: 440.1k / 337.5k (1.30), 22 iterations, 7 at overuse 2;
- b554511, seed 2: 450.9k / 261.0k (1.73), 24 iterations, 3 → 1 → 0 over the last 8;
  `clk_sys` limiter `b.ep.px.rd[4]`, FCLK0 `cap.pc.cap.pq_r[2]` (2.22 / 8.08 ns);
- b554511, seed 1: 426.3k / 260.5k (1.64), 18 iterations, 7 → 0 over the last 8;
  `clk_sys` `b.ep.px.j[2]`, FCLK0 `cap.pc.cap.alloc_b[4]` (4.15 / 4.99 ns).

The 128 region's bad seeds ran 1.6–1.8 and 38–45 router iterations (about 30 on the last
1–2 overused wires). FCLK0's limiters on the 110 routes are in `cap_audio`, with long hops
towards x = 110. Follow-ups: 7105949 (registered deskew reset, the seed-2 `clk_px` path
from `lane_locked`) and df10882 (`vrst_p` for `fe_pack`, cp19's largest `clk_px` group).

**Overnight suites on bb30642** (clean worktree at d48e9a5: cp23's RTL plus the bench fix
a02547e; one suite at a time, 2026-12-14 01:12–02:11; `build/pktfix/overnight_summary.txt`):

| Suite | Result |
|---|---|
| `sim/hdmi` | 17 benches, 37/37 tests |
| `sim/fe` video + video_ovf | 11/11 |
| `sim/fe --bugs` | all 28 broken variants caught |
| `sim/capture` | 6 benches, 28/28 tests, including both `full_block_flush` tests in `cap_audio` and `cap_audio_idx16` |
| `lane_align_eq` | seeds 1–8 PASS (own build directory) |

The earlier `audio_e2e` `mode_change_recovers_audio` failure was a bench bug (a02547e):
`TONE.index()` cannot tell a falling-half start of the sine from the rising half.

### cp18: first placement of the real top (host, 2026-12-13)

`build/handoff/results-cp18.tgz` (not in git); netlist `build/mode_a_top_m4` (6db156f), fork
4af8fe5 host build, `--freq 100`, carry-trim, patience 15. Only job PR finished (capture region
on `b.` and `fe.`, beta 0.5): HeAP 5,278 s (best legal placement at iteration 17 of 32,
wirelength 2.23M), SA 272 s; the user stopped the run before any router iteration.

| after placement | PR | gate | target (routed) |
|---|---:|---:|---:|
| `clk_core` | **68.91** | 86 | 71.67 |
| `clk_px` | 154.32 | 155 | 148.5 |
| `clk_sys` | 160.31 | 130 | 125 |
| FCLK0 (`aclk`) | 109.72 | 100 | 100 |
| `tclk_g` | 309.98 | | 148.5 |

- **LUT positions 36,798 of 53,200 (69.2 %).** The capture rectangle holds `b.` (5,707
  positions) and `fe.` (1,212) and is 78 % full (10,566 of 13,600): ~3,650 core positions sit
  inside it, since the region is soft.
- **`clk_core` is already below its target after placement** (routing costs another 9–16 %).
  94 of the 200 worst paths start at one `h264_cavlc` S-stage register (`h264_cavlc.v` ~674:
  `s_valid` / `s_idx` …) and end at clock enables of earlier stages (~365): the combinational
  ready chain from S back through the pipeline (`s_rdy = !s_valid || s_done`, 9 LUT levels by
  A4's count), 13 hops, 10–10.7 ns of 15.3–16.1 ns routing, one 85-tile hop: the CAVLC is spread
  over the die. Other start points: `fe_pack`, `cap_audio`, `rx_deskew`, `h264_slicehdr`.
  A4 left the CAVLC V→S register out because it changes cycle counts; the user has since
  accepted extra cycles within the clock target's margin, so breaking this ready chain (a skid
  / registered-ready stage) is now allowed if the margin holds.
- `clk_px` 154.32 after placement is ~4 % over spec before routing; expect it at or just under
  148.5 routed.

The plan from here: [docs/prompts/closure-plan-mode-a.md](../prompts/closure-plan-mode-a.md).

#### CAVLC ready chain: two-entry skid stage at V (7b55444, 2026-12-13)

- **Change.** In `h264_cavlc` the V stage is now a two-entry skid. V is the head that S reads;
  a second entry X catches U's token when S does not take V in the same clock. U sees
  `v_rdy = !x_valid` (a register), so the ready of U/W/T/C is built from valid bits only, and
  `s_rdy` drives only S, V, X and the FIFO pointers. The run-piece fit uses a registered
  `s_ll`, not the `s_idx`-selected length. Throughput stays one token per clock and the
  U → V → S latency is unchanged (X fills only on a stall). `BUG = 5`: X never captures.
- **Depth is judged per endpoint** (user's decision). Block `ltp` went 10 → 12, but the
  12 is abc9 area recovery: cones with unchanged logic moved too, and a control synth of master
  with an equivalent rewrite moved 15 of 223 endpoints by up to 254 ps (LUT +24). Per-endpoint
  delays with the cells' `specify` figures (`rtl/h264/eval/fanout/wsta.py`, no routing):

  | endpoint | master | skid |
  |---|---:|---:|
  | block worst (`s_w0`, V → S grouping, in both) | 3,571 ps | 3,543 ps |
  | `pst` / `cla` (C) | 3,104 / 3,115 | 2,020 / 2,091 |
  | `c_nlv` / `a_full` | 2,820 / 2,709 | 1,767 / 1,614 |
  | `t_valid` / `w_code` / `u_valid` | 2,473 / 2,709 / 2,455 | 922 / 904 / 650 |

  In master all the ready endpoints start at `s_idx` (9 LUT levels to C's enables); in the
  skid build they start at local registers (≤ 7 levels to C, 1–5 to U/W/T). Six
  endpoints at ≥ 85 % of the worst moved +14 … +127 ps in unchanged logic (`w_lt*`,
  `s_nw`/`s_w1`/`s_l1`, `a_sgn`), within the control's noise. LUT 2,619 → 2,659, FF 1,571 → 1,633.
- **Benches.** `sim/h264/run.py cavlc` (20k blocks) 3/3; broken variants caught: `cavlc`
  BUG 1, 2, 5 (3,000 blocks) and `s3` `CAVLC_BUG` 3, 4, 5 (`streams`).
  `run.py cavlc s3 core` at full size (100k blocks): 3/3, 3/3, 9/9.
- **Regression** (`--quick --profile new --ab` against cff81b9's model): NAL bytes and
  reconstruction identical in 54/54. Cycle counts differ in 11 cases (the A/B check flags
  them): cycles/MB mean 134.998 against 134.994 (+0.004), per case −0.196 … +0.199. 1080p:
  minecraft QP 0 I 148.42 → 148.40 cycles/MB, fractal QP 51 identical.
- **1080p60 requirement.** crowd_run 1080p, 1 I + 9 P, QP 26: FRAME lines (bytes and cycles)
  identical to master, decode == recon. 128.71 cycles/MB × 489,600 MB/s = **63.02 MHz** in
  this run for both (62.9 recorded in `docs/todo-me-combined.md`), against 71.67.
- **Not yet known:** the placed and routed effect (next host package).

### cp19: first attempt P0 → E0, partial (host, 2026-12-13)

Netlist `build/mode_a_top_m5` (master 5b32de4, before the evening's timing fixes); region `b.` + `fe.` at
x 128–183, `--freq 100`. Collected after router iteration 2 of E0 (`results-cp19.tgz`).
- P0 placement: 7,727 s (HeAP 7,497 s), peak 1.1 GB; 37,124 of 53,200 LUT positions (69.8 %); the
  rectangle holds 9,712 of 13,600 positions (`b.` 5,870, `fe.` 1,226).
- After placement: `clk_core` **60.42 MHz** (cp18: 68.91; gate 86), `clk_px` 152.79 (gate 155),
  `clk_sys` 178.86, `aclk` 99.40, `tclk_g` 667.
- `clk_core`: 101 of the 200 worst paths start in `enc.core.u_cavlc` (the run FIFO `rf_m` LUT-RAM →
  clock enables of earlier stages: the S ready chain, cut by 7b55444 in cp20); worst 18.19 ns with
  427 tiles of wire, 11.8 ns routing, longest hop 167 tiles (fanout 272). The list mixes clocks
  (as in cp18): the other starts are `clk_px` registers (agent C, by src attribute): `fe_video`
  `vrst` (57: → fe_pack `sof` → FIFO WE), `fe_csc` `ld_q` (13), `pts_sync` `s2[32]` (8, fixed in
  ec8d015), `hdmi_rx_board` `btn_rx_d[0]` → `rescan` (7); 6 in `fe.ds.lb`, 3 in `ps.cap.pq_end`.
- `aclk` 99.40 after placement is only 9 % above the new 90.91 MHz target; routing has cost 9–16 %
  elsewhere, so watch FCLK0 in cp20 (83.33 MHz, IO PLL / 12, is the next step down).
- E0 (box-budget router): overused wires 89,787 → 58,587 at iteration 2 (CP14 V5 on the draft:
  86,849 → 38,259); overuse is 25 % PINFEED + 25 % LUTINPUT, hottest in the core's half.

### cp20: P0 → E0 on b554511 + SAD_DSP (host, 2026-12-13)

Netlist `build/areafix/cp20_dsp` (b554511, `CORE_DEFS=-DSAD_DSP`), region `b.` + `fe.` at x 110–183,
`--freq 90.91`. Only P0 → E0 ran; the bulk jobs and cp20b were stopped for cp21.
- P0 placement: 3,403 s (HeAP 3,155 s; cp19 7,727 s), peak 1.4 GB; 35,434 of 53,200 LUT positions
  (66.6 %); the rectangle holds 8,624 of 14,400 positions.
- After placement: `clk_core` **83.06 MHz** (cp19 60.42; gate 86), `clk_px` **143.66** (gate 155),
  `clk_sys` 169.09, `aclk` 106.04, `tclk_g` 578.
- The 200 worst paths are capture-side (mostly `clk_px`): `fe.pack.lt`/`ccnt` 65, the parser's ACR
  `cts_zero`/`ra` 28, `b.ep.px.rd` 19 (`clk_sys`, ~2 ns slack), `b.core.dsk.t2` 17, `fe.ds.lb` 16,
  `b.btn_rx` 9 (cp21/cp22 fixes: 84b7d5c, 969544f, dcb9852, 8480785).
- E0 (box-budget router): iteration 1 90,912 overused wires (cp19 89,787); iteration 2 had not ended
  after 33 min and the job was stopped (23:35). SAD_DSP's −860 LUT / −432 CARRY4 did not lower the
  router's starting congestion; the overuse sits in the core's 70–100 % bins (left and bottom), not in
  the capture region. Next: the per-tile LUT density target in cp22 (`make_cp22.sh`).

### cp21: P0 on df10882 + SAD_DSP (host, 2026-12-14)

Netlist `build/areafix/cp21_dsp` (df10882), region 110, `--freq 90.91`, no density target.
- P0: 3,924 s, peak 1.1 GB; 35,698 of 53,200 LUT positions (67 %); the rectangle holds 9,906.
- After placement: `clk_core` 83.85, `clk_px` 142.73 (cp20 143.66, cp19 152.79), `clk_sys` 176.46,
  `aclk` 111.31.
- Worst-path starts (mixed clocks): the registered `rescan` (24, `hdmi_rx_board.v:188`),
  `enc.core.mi_ready` (21, `h264_coefbuf`), `fe.ds.y_sof` (18), `fe.ds.lb` (16), `b.core.dsk.tmax` (16),
  `ps.cap.alloc_b` (15), `b.core.dec.r_ctrl` (12), the parser's `ref_khz` CDC (9).
- `clk_px` after placement stays at 142–144 in cp20/cp21 although each fix removes its limiter; it
  was 152.79 with the narrower region (x 128–183, cp19). Hypothesis: the wider rectangle lets the
  capture logic spread and lengthens its paths in the real top (the test top, without the core,
  routed better with it).

### cp23: P0 → E0 on bb30642, SAD_DSP + PACC_DSP (host, 2026-12-14), partial

Netlist `build/areafix/cp23_dsp` (bb30642, 82 DSP, 33,648 LUT); P0: region `b.`/`fe.` from x 119,
`-o lut-density=0.72`, `--freq 90.91`.
- P0 placement 4,224 s; 35,339 LUT positions (66.4 %); the rectangle holds 10,479 of 13,600.
- After placement: `clk_core` 84.03 (gate 86), **`clk_px` 187.44** (cp21 142.73: the capture fixes plus
  the narrower region), `clk_sys` 172.12, `aclk` **95.45** (now the worst clock: 0.447 ns slack at
  90.91; routing has cost 9–16 % elsewhere), `tclk_g` 457.
- The density target did not even out the bins: the core still has many 80–100 % bins and the bottom
  rows stay nearly empty (the target steers the spreader, not the legaliser).
- E0 (box-budget router): overused wires 85,321 → 53,661 → 34,101 → 23,060 at iteration 4 (cp19–cp21
  started at ~90k and never got past iteration 2); iterations take ~2 h each on the host.
- If `aclk` routes below 90.91: FCLK0 is set by the pump at boot (`fdd2c12`), so 83.33 MHz (IO PLL / 12)
  needs no new place and route, only `FCLK0_HZ` and the divider.
- A0 (default router on P0, after E0 was stopped by the 180-min watchdog at iteration 5): overused
  84,181 → 34,278 → 17,800 → 13,584 → 12,523 → 12,168 → 12,366 (iterations 1–7, ~1 h each): it
  plateaus at ~12k like the draft design's default-router floor (~13.9k). The remaining overuse is the
  core's 80–100 % bins; next: the fork's legaliser honouring `-o lut-density` (agent D, branch
  `lut-density-legalise`).

### cp25: P0 → E0 on bea944a, precise DSP timing (host, 2026-12-15), partial

Netlist `build/areafix/cp25_dsp` (bea944a, SAD_DSP + PACC_DSP); fork 286bb6a6 (density legaliser,
router2 defaults, DSP48E1 timing from X-Ray's SDF: the log says "168 fragments, slow-corner derate
1.070", 82 cells in 15 configurations). P0 as cp23 (region `b.`/`fe.` from x 119, `-o lut-density=0.72`).
Results snapshot of 08:31 in `build/results-cp25-0833/`.
- P0 placement 5,895 s (HeAP 5,645 s), peak RSS 1.2 GB; 34,657 LUT positions (65.1 %).
- After placement, **the first figures with every DSP path timed**: `clk_core` **76.42** (target 71.67,
  gate 86; cp24's 45.99 was the stopgap DSP table), `clk_px` **138.48 (fails 148.5)**, `clk_sys` 159.95,
  `aclk` 111.97, `tclk_g` 499.
- `clk_px` fails on one path family only: `fe_ds.y_sof` → `fe_pack` → `fe_afifo` `full` (12 hops,
  −0.537 ns; next −0.025 ns from the same start); every other `clk_px` path has ≥ 1.17 ns. Fixed in
  `d7996ee` (`fe_afifo`: `full` from registered `wused` only, `push` selects at the end; formally
  equivalent, yosys equiv_induct, BUG 0 and 8; afifo/pack/video/video_ovf benches pass). Depth
  (wsta.py, `fe_video`): worst 2,851 → 2,672 ps, `l_full` 2,851 → 2,048; `lfifo.rptr` 2,323 → 2,390 is
  abc9 remapping (unchanged read-side RTL; `fe_afifo` alone: `rptr` 2,009 → 1,513).
- Worst core paths after placement are long hops, not depth: `p_s1` `c4` → `p_pdec` SR (90-tile hop,
  detour 12–25), `u_ip.kx` → `u_mc.lm` BRAM address (110-tile hop), `p_recwr` `b_n` → `s2_ipred` CE.
- E0 (box-budget router + router2 defaults, 4 threads): overused wires 89,622 → 62,243 → 41,023 →
  29,587 → 21,494 (it. 5) → 13,201 (7) → 8,033 (10) → 6,061 (13) → 5,485 (16) → **5,055 (20)**,
  ~13 min/iteration; below cp23's ~12k plateau but down only ~100 per iteration at the end. Peak RSS
  2.3 GB. Final (`build/results-cp25-final/`): the minimum stayed 5,055 at iteration 20; then 5,274 →
  5,461 → 5,553 → 5,623 → 5,870 → 6,130 → 6,272 → 6,666 (iterations 21–28, 13–15 min each), and
  run.sh's stop rule (overuse rising 8 iterations in a row) ended it at 10:22 after 7.7 h. A0 (default
  router on P0) started then: 89,974 at iteration 1.
- **Where the overuse is** (iterations 5/6/20 heatmaps, cells assigned to blocks through their named
  nets, `build/results-cp25-0833/hotmap*.py`): the core at **x 48–80, y 48–104** plus the corner under
  the PS7 at x 24–64, y 104–120 (corrected by the floorplan agent: the coordinate CSVs have one row
  per x; hotmap3.py's rectangle x 8–64 / y 56–112 mostly covers the PS7 hole), on short wires (doubles,
  singles, LUT inputs; not the DSP buses suspected after cp23). The bins there are 40–70 % LUT-full:
  through-traffic between the pocket under the PS7 (u_ip, u_mc, u_psad DSPs, window BRAMs) and the
  band above it (u_x). Core blocks are spread over the whole chip (u_x.u_inv x 53–138 / y 1–154, u_p.u_me x 30–147 / y 5–154, u_s1.u_sad x 39–158,
  u_p.u_mc x 13–110). Next lever: a core floorplan (soft regions per block group), not density.

### cp26: core floorplans A/B on d7996ee (host, 2026-12-15), partial

Netlist `build/areafix/cp26_dsp` (d7996ee), binary and chipdb as cp25; plans from "cp26 core floorplan"
below. Snapshot of 11:42 in `build/results-cp26/` (EB routing, P0 placing).
- **PA (plan A) failed** in HeAP's first strict legalisation after 931 s: "Unable to find legal placement for
  cell … SLICE_FFX in its region `enc.core.u_p.` (X59..97 Y1..129) after 272,721 attempts", with 14,660 of
  24,000 FF sites free and 8,316 held by another region's cells. Plan A's S2 rectangle encloses P's, so S2
  cells take sites inside P first; the free FF sites left are in slices whose control sets (clock, CE,
  SR) don't match. Nested regions of different rectangles are a fork legaliser limitation; plans that only
  share identical rectangles (B) place. EA had no placement (exit 125).
- **PB (plan B) placed in 1,812 s** (HeAP 1,615 s; cp25's P0 5,895 s). After placement: `clk_px` **200.24**
  (the afifo fix; cp25 138.48), `clk_sys` 157.11, `clk_core` **79.67** (cp25 76.42; gate 86), `aclk`
  **80.83 (fails 90.91, and 83.33)**, `tclk_g` 597. 34,937 LUT positions (65 %); a few cells per region
  outside their rectangles (≤ 17).
- `aclk`: the worst paths are all `ps.cap` (`cap_audio.v` `sent_w` → `room`/`big`/`blen` → `avail_r`, 19
  hops, 333 tiles of wire, a 133-tile hop, 8 reversals; cp25 had them at +2 ns). `ps.cap` is unconstrained;
  cp25 kept it compact at x 133–172 by the capture side, PB spread it over x 57–129 across the core
  regions.
- `clk_core` worst: `enc.seq.st` → `u_win` (`p_refwin.v:254/291`), 6–7 levels, an 89-tile hop: enc.seq
  (unconstrained, median x 128 beside enc.regs) drives u_win at x ≈ 77.
- EB: 82,674 overused wires after iteration 1 (cp25 E0 89,622).
- Plan C (B + `ps.cap.` in the capture rectangle + `enc.seq.` in the P cluster's rectangle) was packaged
  as the first cp27 and never run (superseded below).
- **EB (plan B) final state** (`build/results-cp26b/`, 12:41): 82,674 → 50,532 → 29,548 → 18,182 → 11,763
  (it. 5) → 3,027 (9) → 1,251 (14) → 882 (20) → **691 (27)**, then 710–840 (28–35); ~6 min/iteration
  early, ~2 min late, 2 threads. Seven times lower than cp25's floor (5,055). The rest is local: x 72–96,
  y 64–96 (peak x 80–88, y 80–88), doubles/singles and LUT-input pins; the bins there are 70–85 %
  LUT-full. It is the overlap of B's P-cluster rectangle (x 58–97) with u_x's (x 81–118, y 30–104): 3,131
  cells, u_mc and u_x.u_inv. High-fanout nets cross it: `u_mc.psel` (68 sinks at y 75–101, driver at
  y 121), `u_ip.p0_blk[0]` (70 sinks, driver at (115, 132)), `u_win.l5_c[4]`, `ly_rot_rep`/`ly_tag_rep`.
- Plan D (u_x's rest at x 98–118) does not fit (93 %, no BRAM site); **plan D93** (x 93–118, y 10–104:
  overlap only on the BRAM column 93–97) does: 63 % own fill, BRAM 19 % spare, no tile above 80 %
  projected; matched in the fork (`check.sh D93`, 5,711 u_x cells, no warnings).
- cp27 (second build, `make_cp27.sh`): R1–R3 route PB's placement (shipped) with congestion growth 2.0 +
  box budget, 1.0 + box budget, 0.5 without box budget; P4/E4 place and route plan D93.

### cp27: router settings on PB, plan D93 (host, 2026-12-15)

`build/results-cp27/`. Every router on cp26's PB placement (2 threads), stopped by run.sh's rule (overuse
rising 8 iterations):

| job | congestion growth | box budget | iteration 1 | minimum (iteration) | stopped at |
|---|---:|---|---:|---:|---:|
| cp26 EB | 0.5 | yes | 82,674 | **691 (27)** | (35, 840) |
| R1 | 2.0 | yes | 82,674 | 2,762 (8) | 16 (4,088) |
| R2 | 1.0 | yes | 82,674 | 1,935 (16) | 24 (2,722) |
| R3 | 0.5 | no | 83,129 | 2,935 (15) | 30 (4,582) |

Faster congestion growth and dropping the box budget both converge worse.
- **P4 (plan D93) failed** after 5,533 s (HeAP iteration ~9) in the fork's strict legaliser, as cp26 PA:
  one SLICE_FFX of `enc.core.u_x.` (X93..110 Y10..103) not placed after 217,489 attempts with 7,243 of
  10,192 FF sites free (29 FFs of the region left). A fork bug, not capacity: the search treats legal
  sites over the tile density limit as illegal (`density_rejects`) and has no fallback for a region
  cell. Fix in progress on fork branch `region-legalise-fallback`. E4 had no placement.
- Next: cp28 (`make_cp28.sh`): growth 0.25 / 0.35 / 0.5 (EB repeated, spread) / 0.5 with a 40-tile
  loosest box, all with the box budget, on PB.

### cp29: first routed mode A design (host, 2026-12-15)

Netlist `build/areafix/cp29_dsp` (3244b68: mode A + the TV drop-out fixes, no diagnostic counters), fork
`sa-region-window` 4ed0f189. Placement: cp29's first P5 (plan D93), which hung in placer1's refinement
(fixed in 6241cf2d), read from the user's core dump and refined on the VM with `-o place-from` (clk_core
85.11, clk_px 201.37, clk_sys 163.37, aclk 100.63 after placement). Results `build/results-cp29/`.
- **E5** (router2, congestion growth 0.5 + box budget, 4 threads): 79,964 overused wires after iteration 1,
  **0 at iteration 34**, 1,013 s, peak RSS 2.6 GB.
- Routed: clk_core **74.88** (target 71.67), clk_px 174.67, clk_sys 133.46, tclk_g 457.88, aclk **83.02**
  (fails 90.91 and / 12 = 83.33; passes / 13 = 76.92, allowed by PLAN §13).
- Bitstream: `rtl/top/bitstream.sh build/results-cp29 E5` → `build/bit/results-cp29-E5/mode_a_top.bit`,
  sha256 fc2f4f87128a5193643504d6c7faf17239982d8e7a16bf0a23057c93bc23bd47. The pump runs FCLK0 at IO PLL / 13
  (sw/pump/clk.h, `make pump-test` 474 checks pass; build/pump/pump.bin sha256 3d9f78cb…).

### First board run end to end (user's host, 2026-12-15): Phase 7 gate, `v0.1`

`tools/boardtest` package bt29 (cp29 E5 bitstream, pump 96a331c, FCLK0 / 13), board 192.168.2.254,
host 192.168.2.100; results `build/results-bt29b/`, recording `build/handoff/rec.mkv`. (The first attempt
received no frames: the host's firewall.)
- HDMI IN 1080p60 locked (TMDS 148.504 MHz, lanes/deskew locked, no errors); passthrough on the TV.
- `mirrorctl record`, mode A, `bitrate=20M` CBR, 60 s: 24.40 Mb/s on the wire, 137,392 datagrams, 0 lost,
  0 CC errors. Board status: 1,795 frames encoded, 181 IDRs, enc_drop_in 0, enc_aborts 0, AXI errors 0,
  audio late 0. `check_ts.py --video --ffmpeg`: PASS; 1,791 frames decode with no messages; audio
  bit-exact against ffmpeg's decode (one gap, allowed); H.264 1920×1080 Baseline L5.1, full range, BT.709.
- The user judged the Phase 7 gate passed; tagged `v0.1` (`releases/v0.1/`). Not yet run: the 1-hour
  A/V-sync recording, x265 recordings, CBR across content types.
- **Quality / "popping":** per-frame slice QPs (`build/popping/`) show IDR QP bang-bang: an IDR at QP 23
  (183 KB, 2.2× the per-frame budget) is followed one period later by an IDR at **QP 51**, then P frames
  decay 47 → 23 by RC_QP_STEP; 8 IDRs at QP 51 in the minute, QP floor 23 (the scene-cut guard at 20 Mb/s)
  while ~45 % of the TS was null padding. The rate control's guard, frame cap and buffer-room loops
  override the step limit (`rc.c` `rc_next_qp`). Fixed: "Rate control: IDR pumping fix" below.
- Next package bt30: `frames=all` (encoder `FE_CFG[1]`: every frame of the 60 fps source, 1080p60) at
  100 Mb/s; openFPGALoader bundled.

### Rate control: IDR pumping fix (host, 2026-12-15)

**Cause** (evidence: `build/popping/replay.c` feeds the recording's slice QPs and sizes through
`rc.c` and reproduces 1781 of the 1791 recorded QPs, with each decision's stages printed). The IDR
was predicted as P intercept (log2 bits at QP 0) + IDR/P offset − IDR slope × QP. On the still
desktop, the P frame after an IDR is nearly free and the next one is not; coded at QP 25 then 23,
that read as a slope of 1.6 log2/QP and put the P slope at its limit (112/256) in one frame, while
the IDR slope sat at its floor (32/256) after the 51 ↔ 23 swings. At QP 23 that misjudged the IDR
by (112 − 32) × 23 / 256 = 7.2 log2, ×150: at 50.196 s the model predicted 56.7 Mbit at QP 27 for an
IDR that came out 1.5 Mbit at QP 23. The frame-cap loop (4× budget), which overrode the step limit,
raised the IDR to QP 51. The buffer was nearly empty (0.15 of 8 Mbit) and the scene-cut guard held
the QP only at 23–27, so neither of those caused it. The P frames after that IDR came down 4 QP a
frame and refitted the P slope back to ~33, so the next IDR was predicted right and got QP 23. Then
the P slope went back to its limit: the same thing every two IDR periods. Reproduced in `pumphost`
with a "desktop" clip made from two IDR periods of the recording (`test/rc_trace_desktop.py`,
added to `rc_trace_1080p.txt`): IDRs alternated between QP 23 and 47.

Two more defects turned up in the closed loop (`venc.c`). `venc_poll` decided a QP for every frame
reported, and a decision that was replaced before its frame started stayed in the in-flight list.
The frame just reported (an IDR, say) then counted twice in the next projection, and the P frame
after it was raised by up to +5. At 240 Mb/s 60 fps VBR the 16-entry queue of frames waiting for
the mux filled up, so reports reached the rate control late and its QPs landed on later frames
than intended.

**Change** (`sw/pump/rc.c`, `rc.h` design comment rewritten, `venc.c`):
- An IDR is predicted as the P prediction at the same QP × the IDR/P ratio, with one slope for
  both. A wrong slope then errs only over the few QPs between the frames, not back to QP 0.
- The observed slope is clamped to [1/8, 7/16] before averaging, so one content change moves
  the slope by at most a quarter of that range.
- The IDR/P ratio is updated at the first P frame after an IDR. It takes the smaller of two
  ratios: the IDR against the P model before it (right unless the IDR fell on a scene cut) and
  the IDR against that first P frame (right at a cut). An IDR predicted too large gets a raised QP,
  which is the pumping. One predicted too small only costs the P frames after it a little.
- The frame cap raises the QP only within RC_QP_STEP. It shapes the rate and does not affect
  timing, since a frame over it still arrives in time. The scene-cut guard and the buffer-room
  check stay as timing overrides of the step limit; in the simulations they act only in the
  first 1–2 frames after a cut (or the start), where a hard-content IDR coded at the easy
  content's QP has filled much of the buffer.
- The guard still applies to IDRs. A cut is as likely to land on an IDR, and exempting IDRs
  would code them below their P frames, which is pumping the other way. It still holds easy
  content at QP ≥ ~23 at 20 Mb/s with the 400 ms buffer; a lower floor needs a larger `delay_ms`
  (computed for 900 ms: QP ≥ ~11).
- The CBR fill target is now 1/2 of the buffer (was 1/4). Compared with 1/4, with the other
  changes in place: the same mean QP, lower peak QPs (mixed scenario, CBR, max QP 42/51/46/32/45
  → 39/46/36/25/38 at 20M30/20M60/50M30/100M30/100M60) and fewer frames at QP ≥ 45 (20M60: 16 →
  10). The cost is less room, so the guard binds more often (604 → 1895 frames raised, mixed CBR
  runs). VBR keeps 3/4.
- `venc_poll` makes one decision per poll, after all reported frames. Only the frame being
  encoded is in flight (`rc_keep_inflight` / `rc_flush_inflight`), and the step limit is measured
  from the frame the next one follows (`rc_prev_qp`). `VENC_Q` 16 → 128, enough for the frames in
  a 2 s delay at 60 fps.

**Tests.** `pumphost --check-qp-jumps N` fails on any QP step larger than N between consecutive
coded frames (this covers an IDR against the P frames on both sides). It skips the first IDR
period (at least 10 frames) after the start and after each scene cut of the scenario. It also
prints max |dQP|, the IDR − previous-P |dQP| (max and mean) and the number of frames at QP ≥ 45.
`sw/pump/test/rc_matrix.sh` (in `make pump-test`) runs desktop:45 and the mixed scenario at
20/50/100/240 Mb/s, 30 and 60 fps (frames=all, 1500-tick period), CBR and VBR: 32 runs, each with
`--check-cbr` (3 % CBR, 6 % VBR: per-segment rate, no late AU, no overflow, no input drops) and
`--check-qp-jumps 4`. All 32 pass. Before the change 22 of 32 failed: the 4 desktop runs at 20 Mb/s, the 2 at
50 Mb/s 60 fps and all 16 mixed runs (the mixed 100M30 VBR run also failed `--check-cbr`). The 6 existing rcsim runs also get `--check-qp-jumps 4` and pass. `make pump-test`:
host_test 478 checks with 0 failures, all rcsim checks PASS, loopback PASS. `make pump` builds.
Expectations changed on purpose:
- cap test: the IDR of 12×P content now sits at P + 4, 4.55× the budget (was ≤ 4.2×);
- venc test: one QP write per poll (2, was 5 with 4 entries in one poll).

Before and after, the same trace and `pumphost` (before = the sources at 567b010), 45 s,
`--check-qp-jumps 4`. Columns: max |dQP| (normal operation, with the first IDR period after
start/cuts in brackets), the IDR − previous P |dQP| (max, mean), frames at QP ≥ 45, video rate in
% of `bitrate` over the whole run (padded segments included). No late AUs and no overflow in any
run, before or after.

| run | QP min/mean/max | max \|dQP\| | IDR−P max / mean | QP ≥ 45 | rate % | check |
|---|---|---|---|---|---|---|
| desktop 20M 30 CBR, before | 23 / 27.1 / 47 | 24 (4) | 24 / +11.5 | 63 | 32.5 | FAIL |
| desktop 20M 30 CBR, after | 23 / 23.3 / 27 | 2 (4) | 0 / +0.0 | 0 | 46.0 | PASS |
| desktop 20M 60 CBR, before | 23 / 28.9 / 51 | 28 (4) | 28 / +13.9 | 266 | 59.2 | FAIL |
| desktop 20M 60 CBR, after | 23 / 24.5 / 27 | 3 (3) | 3 / +1.5 | 0 | 82.5 | PASS |
| desktop 100M 30 CBR, before | 10 / 10.0 / 18 | 0 (4) | 0 / +0.0 | 0 | 22.8 | PASS |
| desktop 100M 30 CBR, after | 10 / 10.0 / 17 | 0 (4) | 0 / +0.0 | 0 | 22.8 | PASS |
| desktop 100M 60 CBR, before | 10 / 10.0 / 18 | 0 (4) | 0 / +0.0 | 0 | 45.7 | PASS |
| desktop 100M 60 CBR, after | 10 / 10.1 / 17 | 1 (4) | 1 / +0.5 | 0 | 45.0 | PASS |
| mix 20M 30 CBR, before | 23 / 32.1 / 51 | 25 (17) | 25 / +5.2 | 21 | 86.5 | FAIL |
| mix 20M 30 CBR, after | 23 / 31.4 / 39 | 4 (11) | 4 / +0.8 | 0 | 89.1 | PASS |
| mix 20M 60 CBR, before | 23 / 36.6 / 51 | 23 (19) | 23 / +5.2 | 121 | 91.6 | FAIL |
| mix 20M 60 CBR, after | 23 / 36.1 / 46 | 4 (7) | 4 / +0.7 | 10 | 92.1 | PASS |
| mix 100M 30 CBR, before | 10 / 19.1 / 51 | 31 (4) | 31 / +1.8 | 3 | 81.1 | FAIL |
| mix 100M 30 CBR, after | 10 / 18.9 / 25 | 4 (4) | 4 / +0.9 | 0 | 82.6 | PASS |
| mix 100M 60 CBR, before | 10 / 23.8 / 51 | 24 (11) | 24 / +3.5 | 12 | 85.6 | FAIL |
| mix 100M 60 CBR, after | 10 / 23.4 / 38 | 4 (4) | 4 / +0.9 | 0 | 86.3 | PASS |

The desktop clip at 100 Mb/s sits at `qp_min` (10) both before and after: the bang-bang needs
the guard's QP 23 floor at 20 Mb/s. On the mixed scenario, an intermediate version without the first-P update still raised IDRs
by 8–10 QP after the static → old_town cut. The IDR/P ratio learnt on still content (~48×) sat
at its 64× limit and was unlearnt by only 1/4 per IDR (replay at 15.33 s: ratio 1536/256 log2,
room check → QP 41 against P frames at 31). The largest IDR (× budget) is the same before and after in 31 of the 32 runs, because it is
always a scene-cut IDR or easy content. The exception is desktop 20M 60 CBR: 4.40 → 4.56×. With the recorded history fed open loop (the QPs the board
coded, not a closed loop), the new controller picks 23–25 for the IDRs the board coded at 47–51.
Not verified on the board yet.

### Colour: full-range RGB taken as limited (board, 2026-12-15)

`tools/boardtest` bt34 `--pattern` (results `build/results-bt34/`): the user's PC (AMD Radeon, Linux, Xfce,
1080p60 RGB) sends full-range RGB without Q = 2 in its AVI InfoFrame; `fe_frame` follows CEA-861 (RGB,
Q = 0, CE format → limited) and stretches. Pump status `fe_in=rgb fe_in_range=limited`; `pattern.py check`:
best match "full RGB taken as limited", 4.0 codes rms (correct 7.3, BT.601 11.1). Levels 0–16 → Y 0, 20 →
5, 228 → 248, 236–255 → 255; the grey ramp ×1.16 (34 → 21, 221 → 240). This is the user's crushed blacks and
clipped highlights (detail lost in bright skin). Viewing in VLC 3 with VA-API added its own range error
(mpv shows the files correctly). Fix: the input range override (PLAN "Later TODOs (HDMI)", agent, b2eafb6 on);
workaround: Kodi "Use limited colour range (16-235)".
Also seen: the source sends no HDMI audio while a still image is shown; the TS then has no audio PES and
the MKV an empty audio track (a later item: silence from the pump instead).

### Audio: silence while the source sends none (pump, host, 2026-12-15)

The board case above (bt31/bt34: a still image, no HDMI audio, `cap_blocks=0`, the TS without
audio PES, the MKV with an empty FLAC track) now gets an audio track from pump (user: "have
the pump send silence"). Design (`sw/pump/mux.c`, docs/protocol.md "Silence"):
- **In the mux**, not the capture backend: the mux knows the packet clock (PCR), the end of
  the last audio PES and the PMT rate, and real blocks always win. Mode A only
  (`mux_set_silence` in `tsnet.c`); audio-only and `source=synth` unchanged.
- No real block for 100 ms (at most half of `delay_ms`) after the end of the last audio PES:
  302M PES of zeros, 192 samples each, PTS continuing it sample-exactly; V = U = 0, C = a
  consumer channel status block for the rate, F on each PES's first sample; rate = the PMT's
  (last real rate, else 48 kHz). PTS − PCR ≈ `delay_ms` − 104 ms (395 ms at `auto`).
- Audio back: the gap to the real block's PTS is filled with silence (whole samples), then
  the block goes out unchanged (another rate: a new PMT version first, as before). A real
  block is seen ~4 ms after its last sample, far inside the 100 ms, so silence never
  overtakes real audio; `aud_silence_jumps` counts it if it did (overlap > 2 ticks, or a gap
  > 1 s, which is not filled). Status: `aud_silence_blocks`, `aud_silence_jumps`.
- **Capture clock:** without audio the PL clock lock had nothing to follow (bt31:
  `cap_clock=0`, `v_lead_ms=1404` with `delay_ms_used=500`: PCR on the bare ARM timer). It now
  also reads the capture engine's `CAP_PTS_LO/HI` at the start and every 20 ms (a lower
  bound, like the blocks), so the silence, the PCR and the video PTS are on the PL clock
  from the first packet. Target-only code, built, not run on the board yet.

Host results (`make pump-test`, all pass; pumphost mode A 320×180, synthetic source muted
with the new `pumphost --mute`, checked by `check_ts.py --mute --ffmpeg --video`):

| case | before (no silence) | after |
|---|---|---|
| no audio at all, 5 s (`sc`) | 0 PES, ffmpeg "Cannot determine format of input 0:1", FAIL | 1224 silence PES, 4.896 s, ffmpeg decode bit-exact, PASS |
| muted 1–2 s (`sa`) | — | 250 silence PES (48000 samples, exactly the window), real 191808 samples bit-exact, `--strict-end`, PASS |
| 44.1 kHz, muted 0–1.5 s and 3 s–end, across the 33-bit wrap (`sb`) | — | 2 runs, 780 PES, real bit-exact, PASS |
| audio-only 32 kHz, `--delay 40` (grace 20 ms), muted 1–2 s (`sd`) | — | PTS − PCR min 12.9 ms, PASS |

Broken variants in `make pump-test`: the no-audio case with `--silence off` must fail
(it does: "only 0.000 s of audio"), and `sa` checked against a wrong window must fail
("outside the mute windows"). `host_test` (`ts_test.c` silence tests): silence from t0 at
48 kHz, the gap fill before a 44.1 kHz source (PMT change once), silence at 44.1 kHz after
it stops, an overlapping block counted and still sent, off = no silence.
mirrorctl (fakeboard.py streaming the pumphost files, `mirrorctl record`, rtx): no audio
(`sc`): MKV written, FLAC 48 kHz 235008 samples sample-exact to the TS; muted 1–2 s (`sa`):
sample-exact from the first IDR; without silence (`sx`): ffmpeg fails, no MKV (the board's
symptom). `check_video.py` reports the H.264 of pumphost's looped test stream as not
bit-exact also for the unchanged `va.ts` (with audio): a property of that test stream or the
checker, not of the silence; not looked into.

### Phase 7 exit (2026-12-15): recorded as passed, assumed pending the exit runs

The user closed Phase 7 on the first end-to-end board run (`v0.1`) and asked for the exit checks to be
recorded as passed, to be revised if a run fails. What was measured and what is assumed:

| Exit check | Measured on the board | Assumed (to run: `tools/boardtest/exit.sh`, bt35) |
|---|---|---|
| H.264 1080p30 + lossless audio alongside the 1080p60 passthrough | yes: 60 s runs, video decodes (1,791 frames), audio bit-exact, 0 datagrams lost; passthrough on the TV throughout (its blanking at 1080p60 → 1080p24 was the source's refresh switch) | — |
| `mirrorctl` copy | yes (MKV, H.264 copy + FLAC) | — |
| `mirrorctl` x265 at a CRF and at a bitrate | — | steps 5, 6 |
| Plays in VLC/mpv, colour levels correct | mpv yes; VLC 3 + VA-API misreads full range; the board stretched the PC's full-range RGB (pattern test: "full RGB taken as limited") | step 1 with `in_range=full` on the new bitstream |
| CBR across desktop, game and film | desktop, film: wire rate within 0.5 % per second at 20 Mb/s (old rate control) | steps 2–4 with the fixed rate control (2d15f87) |
| A/V sync over 1 hour, no TS continuity errors | 0 continuity errors in every run (≤ 60 s) | step 7 (the sync clip, `avsync.py`) |
| Overnight passthrough soak | dropped as a gate (user, PLAN §13) | — |

Also beyond the Phase 7 target, on the same bitstream: **1080p60 encoding** (`frames=all`) at 100 and
240 Mb/s with no dropped frames (Phase 11). Changes since `v0.1` that the next board package carries:
the rate-control pumping fix, the input range override (new bitstream), audio silence when the source
sends none (ca7f578), and the capture-clock lock to the PTS register (not yet run on the board).

### Input range override (agent, 2026-12-16)

The fix for "Colour: full-range RGB taken as limited" above (PLAN "Later TODOs (HDMI)").
- **RTL** (b2eafb6): `FE_CFG[3:2]` = `fe_cfg[3:2]`: 0 (reset) or 3 auto, 1 full, 2 limited.
  `fe_video` synchronises `fe_cfg[3:0]` (was [1:0]) into the pixel clock; `fe_frame` takes the
  override in place of the RGB range decision (`rgb_lim`; DVI / no InfoFrame included, which
  auto reads as full) and of YCbCr `YQ`. Everything after it (`sel_req`, `frm_flags[2]`, the
  coefficient reload between frames, one frame skipped and `disc` on a change of the effective
  format) is unchanged. `enc_regs` already stored all 32 bits of FE_CFG; "change only while
  disabled" stays the rule.
- **Benches:** `frame` `range_override` (RGB Q = 0/1/2 on VIC 1 and 16, YCbCr 4:4:4 / 4:2:2
  BT.709 / BT.601 with YQ = 0/1/2, DVI, no InfoFrame; overrides 0–3; both output ranges;
  against `fe_model.decode_avi(..., ovr)`), and an override change alone: frame 2 captured
  with the new set and `disc`. `video` `range_override`: 12 steps end to end, byte-exact
  against the model, flags checked, the override changed on the fly through the synchroniser.
  Broken variants BUG 24 (override not applied to YCbCr: caught by `frame` and `video`) and
  BUG 25 (3 taken as limited: caught by `frame`). `sim/fe/run.py`: 49 tests pass;
  `--bugs`: all 31 caught. `sim/enc` `enc_stub` (9) and `pl` (2), `sim/hdmi` `repeater` (2) pass.
- **Pump** (b01069f): `set in_range=auto|full|limited` (default auto) → `venc_pl_start` →
  `FE_CFG[3:2]`; listed after `frames=` in the settings string; protocol.md. Host tests with
  round trip and bad values; `make pump-test` (521 checks, 0 failures at de1adbe) and `make
  pump` pass. `tools/boardtest/run.sh --in-range auto|full|limited`.
- **Synthesis** (`build/areafix/cp30_dsp`, mode_a_top, SAD_DSP + PACC_DSP; against cp29_dsp,
  v0.1, the only RTL difference is rtl/fe): LUT 33,772 → 33,739 (−33), FF +4 (the two extra
  synchroniser bits × 2), MUXF7 +1. Per endpoint (wsta.py, all 3,264 endpoints): the changed
  logic `fe_frame.fmt` (`f_type`) 1,606 → 1,590 ps (4 → 3 LUTs); `ok_r`, `f_same`, `fe_csc`
  `sel` / `ld` unchanged. Endpoints with unchanged RTL moved by abc9 remapping, as everywhere
  in the netlist (core up to +849 / −500 ps, passthrough side up to +257): `fe_frame.m_ok`
  1,806 → 2,394 ps (3 → 2 LUTs plus the `h_active` / `v_active` limit compares now as two
  carry chains; settles in the blanking), `at_end` 1,564 → 1,703 (5 → 3 LUTs); the
  `fe` worst endpoint 2,918 → 2,791 ps, the `enc` worst unchanged (4,738). Not placed (the
  orchestrator packages it; same plan D93 + `-o place-from` flow). Not on the board yet.

### Phase 7 exit runs on the board (2026-12-16, bt35a/bt35b): Phase 7 complete

`tools/boardtest/exit.sh` on the v0.1 bitstream with the pump at b06daff (rate-control fix, silence,
`in_range`); results `build/results-bt35b/` (`exit_summary.txt`). 1080p30, 20 Mb/s CBR. The user reports
all tests passed, skipped the game step, and closed Phase 7.

| Step | Result |
|---|---|
| 2 desktop, 60 s | PASS: 30.02 fps, wire rate 24.39–24.41 Mb/s (0.1 % spread), QP 23–30, 0 datagrams lost, CC 0 |
| 3 film, 60 s | PASS: 30.02 fps, 24.40 Mb/s (0.0 %), QP 23–30, 1 datagram lost and recovered by rtx, audio bit-exact |
| 4 game | skipped (user) |
| 5 x265 CRF 18, 30 s | PASS: HEVC 1920×1080 decodes cleanly; stream 24.36–24.44 Mb/s |
| 6 x265 20 Mb/s, 30 s | PASS: HEVC decodes cleanly; 24.23–24.57 Mb/s (1.4 %) |
| 7 A/V sync, 60 min | user reports PASS (run from bt35a; its results not brought back; bt35b's attempt stopped at once: no desktop session) |
| 1 colour | PASS on the cp31 E7 bitstream (bt36, `in_range=full`): "correct (full RGB, BT.709)"; see "Colour check on the board (bt36)" |

Confirmed on the board along the way:
- **The IDR pumping fix** (2d15f87): QP 23–30 at 20 Mb/s in every step, no IDR at 51.
- **Silence and the capture-clock lock** (ca7f578): in step 2 the PC sent no audio; the pump sent
  14,975 silence PES (59.9 s), `aud_silence_jumps` 0, `cap_clock=1`, `v_lead_ms` 392 (1,404 in bt31
  without the lock); check_ts PASS with a decodable audio track.
- `aud_late` 0 everywhere; one audio discontinuity flag per step with real audio (its start).

### cp30: the input range override netlist, not routed (host, 2026-12-16)

Package `build/handoff/cp30.tgz` (`make_cp30.sh`): netlist `build/areafix/cp30_dsp` (v0.1 + `FE_CFG[3:2]`),
fork 4ed0f189, the DSP-SDF chipdb. Results `build/results-cp30/` (run 01:15–04:42 host time).

| Job | What | Time | After placement (clk_core / clk_px / clk_sys / aclk) | Router: overused wires |
|---|---|---:|---|---|
| P6 | plan D93 (cp29 P5's floorplan), seed 1 | 1,862 s | 81.11 / 192.94 / 171.50 / 121.43; LUT positions 65.5 % | – |
| E6 | router growth 0.5 + box budget, 4 threads, on P6 | 5,518 s | – | 83,300 → **1,450** (it. 27) → 2,338 (it. 35): stopped, rising 8 in a row |
| PC | plan C (`u_x` at x 81–118), seed 1 | 2,622 s | 76.65 / 164.91 / 162.92 / 121.20; 65.1 % | – |
| EC | the same router, 2 threads, on PC | 2,334 s | – | 84,328 → **271** (it. 36) → 605 (it. 58): stopped |

- **Neither routed**, so there is no cp30 bitstream. All post-placement clocks pass their gates except
  clk_core (86 is the "routes to ≥ 71.67" margin; P6 81.11, cp29 P5 85.11).
- **E6's hot spot** (iteration 35 heatmap): x 48–111, y 40–80, the D93 P cluster (`u_win`, `u_psad`,
  `u_me`, `u_mc`, `ly_`, `psad_`, `enc.seq`, x 58–97) and the left of `u_x`; the worst nets are `u_win`'s
  `l5_c` / `l4_sc`, `enc.regs.ra`, `ly_tag_rep`. That region is 72 % LUT-occupied in P6 (76 % in PC), over
  the ~70 % rule (pnr-tips §4.2). SINGLE/DOUBLE wires and LUT inputs carry half the overuse.
- **EC's hot spot**: x 56–103, y 72–112, the plan-C overlap of the P cluster with `u_x` (as cp26 EB).
- cp29 P5 used the same plan and seed on a netlist that differs in a handful of cells (−33 LUT, +4 FF);
  it routed to 0 in 34 iterations. So the plan is not the problem: one placement routes and the next
  doesn't. A re-synthesis renames every anonymous cell (35,348 of 76,847 names survive), so `-o
  place-from` cannot reuse P5.
- **Seeding from P5** (VM trial, `build/cp31_seed/trial/`): `rtl/h264/eval/handoff/seed_from_placement.py`
  writes P5's tile for each surviving name and the median of the seeded neighbours for the rest (41,467;
  32 unseeded); the fork's `--placer-heap-seed` reads it. With `--placer-heap-legalise-only` (legalise those
  positions, no solve) the result is poor: legal wirelength 3.62 M, 2.71 M after refinement (P6 1.57 M),
  clk_core 45.66 / clk_px 120.55 / clk_sys 93.85 / aclk 62.19 after placement. Not shipped.

**Next: cp31** (`make_cp31.sh`, `build/handoff/cp31.tgz`, sha256 9a7f0a01…): the same netlist, binary
and chipdb as cp30. Group 0 alone: P7 (D93, a fresh random seed `-r`, logged) → E7 (E5's router, 4
threads). Group 1, 4 at a time: PH (D93 with HeAP solving from `inputs/P5.seed`) → EH; P8 (D93,
lut-density 0.68, `-r`) → E8; P9 (D93, `-r`) → E9; SC (router growth 0.35 + box budget on cp30's PC,
shipped). The first route to reach 0 gives the colour-fix bitstream (then a `tools/boardtest` package).

### cp31 P7: what holds clk_core, and P7m (VM, 2026-12-16)

cp31's first placement P7 (D93, random seed 12686277591255735576) gave clk_core 79.47 MHz after placement
(cp29 P5 85.11). Its route E7 tracks cp29 E5 (8,485 overused wires at iteration 5 vs 8,089).
- **How it was measured** (`build/cp31_core/`): P7's bels dumped with gdb from a reload run (break at
  `jsonwrite.cc:240`, `build/p5core/dump_place.py` in frame 0) and fed back with `-o place-from`;
  hdmi_in_clk relaxed to 12 ns and `--freq 40` so `-o place-metrics` reports clk_core's paths (3,000 paths).
  The re-timed P7 gives the same 79.47.
- **The limit**: ranks 1–35 are all one path family: `enc.core.r_w` (h264_core.v:576) → u_win's
  `wpl = div3(2 mb_width + 2)` multiplier (p_refwin.v:131/118, a DSP48E1 with no registers) → the A
  registers of the five `l1_lq * wpl` DSPs (p_refwin.v:387; yosys moved `wpl`'s register into them) and
  the write path's (:291). 2 hops of 142–162 tiles: the multiplier sat at X158Y155, the sinks at X68.
- **Why**: two of u_win's eight `div3` DSPs (`$mul$103436` = wpl, `$mul$103988` = the chroma read's
  `ctr3`, p_refwin.v:513) get no region label (`build/floorplan/chk_D93_cp30_dsp/labels.tsv`: `-`):
  their names start `$flatten\enc.\core.\u_win.`, their inputs are `enc.core` registers and their outputs
  go to other DSPs / anonymous LUTs. Unconstrained, they land in the far corner (X147/158, Y109/155) in
  cp29 P5, cp30 P6 and cp31 P7 alike.
- **Behind it** (P7, clk_core after placement): `enc.nalwr.sent_w` → nalwr's AW registers 88.1 MHz
  (unconstrained `enc.nalwr`: hops of 116 and 105 tiles, one through x 128 in the capture rectangle);
  `u_p.c4` (p_s1.v:186) → `p_pdec` 90.4; `u_wr.b_n` (p_recwr.v:95) → `u_ip` 92.2; `u_x.co_issued` →
  `u_q.qd_p` 97.3.
- **P7m**: P7 with the two DSPs on free sites of u_win's column (X68Y88, X68Y98), refined only
  (`-o place-from`, 148 s): clk_core **88.14** after placement, clk_px 172.50, clk_sys 173.07, aclk 110.24,
  tclk_g 502.77; wirelength 1.475 M (P7 1.489 M); the refinement moved 15,710 cells by 2.9 tiles on average
  (174 by more than 10). Package **cp31m** (`make_cp31m.sh`, sha256 71953685…): EM (E5's router, 4 threads)
  on it, EN (growth 0.35) as backup. Routing cost 9–16 % so far: expect 74–80 MHz routed.
- **Not done (needs a new synthesis and placement)**: constrain the two DSPs (fork: match
  `$flatten\a.\b.\` names to the prefix `a.b.`; or RTL: compute `wpl` / `ctr3` from local registers or
  without a DSP), and regions for `enc.nalwr` / `enc.feeder` / `enc.recwr` (cp29's routed limit was
  `enc.feeder.st`).

### cp31 E7: routed, all clocks pass (host, 2026-12-16)

E7 (cp29 E5's router, 4 threads) on P7: 79,528 overused wires at iteration 1, 2 from 50 to 52, **0 at 53**,
1,472 s, peak RSS 2.6 GB. Routed: clk_core **72.33** (target 71.67), clk_px 167.76, clk_sys 132.59, tclk_g
462.32, aclk **103.19** (passes 90.91 = IO PLL / 11; the pump keeps / 13 = 76.92 until changed).
Bitstream `build/bit/results-cp31-E7/mode_a_top.bit` (`rtl/top/bitstream.sh build/results-cp31 E7`), sha256
9940cc4a0030d64c860171e72df909272e79db29253011ec2bfe97cdf18d277a: v0.1 + the input range override.
- **Routed clk_core limit** (13.82 ns, 11.16 routing): `enc.nalwr.sent_w[7]` (57,34) → the 29-bit `avail =
  alloc_w - sent_w` chain at (57,92–96) → `big` compare (`enc_nalwr.v:176`, at 73,28) → (92,65/69) `issue` →
  CE of the AW registers at (57,29). P7's estimate for it was 88.1 MHz (+22 % in routing: long hops of an
  unregioned block). The `r_w` → corner-DSP path (P7's placement limit, 79.47) routed faster than this.
- **cp31m**: P7m differs from P7 only in that DSP pair and local refinement, so the nalwr path stays;
  expect its routed clk_core near E7's, not the 88 of its placement estimate.
- The rest of cp31 (PH, P8, P9, SC) was still running at collection; SC at 17,747 after 5 iterations.
- Next: the agent brief `docs/prompts/agent-cp32-core-timing.md` (nalwr chain, unregioned u_win DSPs,
  regions for the encoder blocks, the 90–92 MHz core paths) → netlist cp32_dsp.

### Colour check on the board (bt36, 2026-12-16): PASS

`tools/boardtest` package bt36: cp31 E7 bitstream (9940cc4a…, v0.1 + the input range override) and the pump
at edb4684 (bt35b's); `exit.sh --only 1`; results `build/results-bt36/`. 1080p30, 20 Mb/s CBR, `in_range=full`.
- **colour check: best match "correct" (full RGB, BT.709)**: all 8 colour bars, the 16-step grey ramp and
  the dark steps within 1 code of the expected Y/Cb/Cr (rounding); `fe_in=rgb fe_in_range=full`.
- check_ts PASS, 598 frames (30.05 fps), 24.40 Mb/s with 0.0 % spread, QP 23–27, 45,797 datagrams with 0
  lost, CC errors 0; `fe_err` 0, `enc_axi_err` 0, `cap_axi_err` 0; HDMI 1080p60 locked, no errors; the PC sent
  no audio and the pump sent silence (`aud_silence_blocks` 4,975, jumps 0, `cap_clock=1`).

### cp31: the other jobs (host, collected 11:41)

| Job | After placement (clk_core / clk_px / clk_sys / aclk) | Router, overused wires | State |
|---|---|---|---|
| P8 → E8 | 83.75 / 161.37 / 171.26 / 113.07 (lut-density 0.68) | 82,266 → 15,525 at it. 4 (E7: 14,862) | routing |
| PH → EH | 81.01 / 160.77 / 156.69 / 92.89 (seeded from cp29 P5) | 82,795 at it. 1 | routing |
| P9 → E9 | 77.65 / 192.64 / 172.80 / 103.24 | – | started 11:39 |
| SC (0.35 on cp30 PC) | – | 3,461 at it. 10 (cp30 EC with 0.5: 2,241) | slower than 0.5 |

None of these has a region for `enc.nalwr`, so a route is likely to stop at the same nalwr path as E7.

### cp32: clk_core fixes and floorplan D93f (VM, 2026-12-16)

Agent report `docs/phases/data/cp32-core-timing.md` (0530f05). Netlist `build/areafix/cp32_dsp` (rtl/h264 4ad7a68):
- enc_nalwr burst issue from registers (0c0390d; cp31 E7's routed limit): wsta `sent_w` 4,738 → 1,975 ps;
- u_win's div3 as 7-bit tables (f0c7f11): the two unregistered DSPs gone (DSP48E1 82 → 80);
- the core-clock hard reset registered once in enc_top (4ad7a68; cp31 E8's routed limit, a reset synchroniser
  held in the capture rectangle fanning out to 184 loads).
- Synthesis (checked by main): LUT 33,739 → 33,835, FF +36, CARRY4 −6, DSP −2, BRAM unchanged. Gates (the
  agent's figures): enc benches and broken variants 19/19, p_refwin / p_s1 benches and BUG variants, core
  regression 54/54 identical including cycle counts.
- Floorplan **D93f** (ac352d9): D93 + `enc.nalwr/feeder/recwr/refrd` at x 53–59 y 0–100 (D93e, the agent), the
  capture rectangle y 0–95, `u_cavlc/u_feed/u_sh` at x 151–186 y 96–156 (user: off `u_mbw`).
- **Pre-flight audit** (`rtl/h264/eval/floorplan/audit.py`, `build/floorplan/audit_D93f_cp32.txt`): no stray
  DSPs, no reset synchroniser in the capture region, the AXI masters regioned. Left free on purpose (plan B):
  `u_cb` (898 cells; its `ir_t` drives only `u_mbw`) and `u_wr` (657; a strip region would cut BRAM spare to
  8 %; the agent suggests a running row-start address instead of `a_y * fw` in p_recwr.v:95).
- Package **cp32** (`make_cp32.sh`, sha256 08717473…): P1 (D93f, seed 1) → E1 alone; then P2, P3 (random
  seeds), P4 (lut-density 0.68) with routes. Not done: item 4 (`u_p.c16` → p_pdec 90.6, `u_wr.b_n` → s2_ipred,
  the feeder / pix_ready loop).

### Placement tools and `-o timing-opt` (VM, 2026-12-16)

`rtl/h264/eval/placement/` (README): `dump.sh` (bels of a host placement via gdb), `refine.sh` (`-o place-from`
+ refinement + metrics, ~5 min), `paths.py` (a clock's worst paths grouped by RTL source and region label),
`edit.py` (move cells). Checked: dump.sh on cp31 P7m (76,847 cells) and refine.sh reproduce P7m exactly
(clk_core 88.14); edit.py reproduces the hand-made P7m byte for byte.
- **`-o timing-opt=2`** (upstream's timing-driven placement pass, 30 rounds) after P7m's refinement: clk_core's
  worst path unchanged (88.14, enc.nalwr), `u_p.c16 → dmvy` 92.06 → 90.29: no use here (it moves cells ≤ 2
  tiles; the limits are 100-tile hops). **`-o timing-opt=4,30` crashes** in round 0: `Assertion failure: index <
  length (common/kernel/relptr.h:56)` (fork 4ed0f189; `build/whatif/P7m/opt4/pnr.log`).

### cp36: neither flow routed; cp37 re-routes (host, collected 2026-12-16 ~23:05)
cp36 (cp35 + CAVLC option A, plan D93j, fork 71f9a5cf, seed 1, two flows), `build/results-cp36/`:

| job | result |
|---|---|
| Pon (clock-tree=on, bram-place=on) | HeAP died at iteration 23: CARRY4 `replace_alu$213901…carry4` found no legal site (exit 125, 66 min); Eon skipped |
| Pof (both off) | placed: clk_core 80.55, clk_px 204.79, clk_sys 141.32, aclk 102.89 after placement; LUT positions 67.9 % |
| Eof (0.5 + box budget) | 86,000 → **403 at iteration 37**, then up to 1,390 at 68 (stopped: rising 8 in a row) |

Eof's overuse sits in the motion-estimation area (X 65-100, Y 64-100: u_win / u_me / u_psad / u_p, u_x's edge),
DOUBLE/SINGLE wires and LUT inputs, the spot cp26 EB stalled in. **cp37** (`make_cp37.sh`, `build/handoff/cp37.tgz`
sha256 2ab212be…): the same netlist/binary/chipdb, Pof shipped, routed with slower growth (R35: 0.35, R25: 0.25;
cp31 SC routed at 0.35 in 97 iterations) under a new stop rule `slow` in run.sh (16 rising, < 500 by 80, cap 250);
back-up P68 → E68 (lut-density 0.68, as cp31 E8). The Pon carry failure and the clock-tree model are left for later.

### cp37: R25 routed, all clocks pass; cp38 aims clk_core one PLL step higher (host, collected 2026-12-17 ~01:02)
cp37 (`build/results-cp37/`): cp36's Pof re-routed with slower growth, plus a back-up placement.

| job | result |
|---|---|
| **R25** (0.25 + box budget, Pof) | **routed at iteration 95** (56 min): clk_core **73.17** (71.43), clk_px 154.23, clk_sys **125.99** (125), aclk 99.00, b.tx1 245.70 |
| R35 (0.35, Pof) | min 173 at it. 60, then 3,438 at 115 (stopped: 16 rising) |
| P68 → E68 (lut-density 0.68) | placed clk_core 77.7; E68 stuck at 41-47 overused wires to the 150 cap |

R25's clk_core path (13.67 ns, 11.25 of it routing, 11 LUTs): s2_ipred `out_blk` → s2_xform's `in_ready` (it looks at
`in_blk`) → back through s2_ipred's hand-shake → `u_p.u_mc.lm` BRAM address; it hops between u_ip (Y 105+) and
Y 46-92 (u_x / u_win). An RTL fix (register the ready) is the real cure; clk_sys (+0.8 %) is the thinnest clock.

**cp38** (`make_cp38.sh`, `build/handoff/cp38.tgz`): the user asked for clk_core aimed one divider higher. `clock.xdc`
gains `create_clock -period 13.000 [get_nets { b.mcore.ccore_u }]` (the msys PLL's core output): the fork overrides the
derived 71.43 with it, `b.clk_core` is timed at **76.92** (1000 / 13), the other clocks unchanged (checked on the VM).
The netlist PLL stays / 14. Jobs: C25 (R25 at 76.92), C25t (+ `--tmg-ripup`), P77 → E77 (Pof's settings placed at
76.92, routed as C25).

### cp38r: the s2_ipred → s2_xform ready loop registered; cp38 / cp39 packages (VM, 2026-12-17)
Agent (brief `docs/prompts/agent-cp38-ready-retime.md`, report `docs/phases/data/cp38-ready-retime.md`), commit
**9b265f7**: s2_fwd's room test is a register `rdy_r` computed one clock ahead (exact, SIM-checked every cycle); the
core instantiates s2_xform with `SLOT_CHECK=0` (s2_ipred never issues into an owned slot; SIM-checked), so `x_ready`
is one flop. Gates (agent's figures; the regression summary re-read by main): s2_xform 6/6, s2_broken 12/12 variants
caught (new RDY), s2_ipred/intra 5/5 + 5/5, ipred_broken all caught (PACC variant needs -DPACC_DSP), core 9/9,
`regress.py --quick --profile new --ab` **54/54, NAL bytes, recon and cycles identical**. Netlist: −168 LUT, −47 FF,
DSP/BRAM equal; wsta: the ready loop's endpoints 2.7 → 1.6 ns, `u_mc.lm` address 3.79 → 3.96 ns (picker logic inside
u_ip, unchanged RTL; abc9 noise, no control synth). Same-shape sibling left: `p_recwr` `rec_ready` → s2_ipred → s2_xform
(3.0-3.4 ns in wsta).

Packages: **cp38** (`NO_RETIME=1 make_cp38.sh`, sha256 df16831e…; first build kept as `cp38a`): cp36's netlist, C25,
C25t (`--tmg-ripup`), P77 → E77. **cp39** (`make_cp39.sh`, 51a35258…, built before the gates by the user's choice):
netlist `build/areafix/cp39_dsp` (9b265f7; the agent's `cp38r_dsp` has the identical synth.stat and wsta), PR → ER
(Pof's settings) and PRr → ERr (`-r`). Both time **clk_core at 76.92** (`create_clock -period 13.000` on
`b.mcore.ccore_u`; the PLL stays / 14) and **clk_sys at 133.33** (sysclk 7.5 ns; runs 125). Board package **bt39**
= cp37 R25's bitstream (1486f85d…) + bt38's pump.

### cp38 / cp39 results: C25t routed with margin (bitstream, bt40); cp39 did not place (host, 2026-12-17 ~07:45)
**cp38** (cp36's netlist; clk_core timed at 76.92, clk_sys at 133.33; `build/results-cp38/`):

| job | iterations | clk_core | clk_sys | clk_px | aclk | b.tx1 |
|---|---|---|---|---|---|---|
| C25 (R25 again) | 95 | 73.17 | 125.99 | 154.23 | 99.00 | 245.70 |
| **C25t** (+ `--tmg-ripup`) | 142 | **77.38** | **141.20** | 174.67 | 96.78 | 245.70 |
| P77 → E77 | 95 | 73.17 | 125.99 | 154.23 | 99.00 | 245.70 |

C25 is R25 bit for bit and P77 is Pof (after placement 80.55 / 204.79 / 141.32 / 102.89, as Pof): the tighter
targets alone changed nothing; timing-driven rip-up made all the difference. **Bitstream from C25t**:
`build/bit/results-cp38-C25t/mode_a_top.bit` (e361cce4…), all clocks pass against the real targets; checked in the
placement and the FASM: msys PLL ×8 (VCO 1000), CLKOUT1 / 14 = **71.43 MHz** clk_core, CLKOUT0 / 5 = 200 MHz;
clk_sys is the board's 125 MHz oscillator (BUFG). The netlist (cp36_dsp, synthesised 12-16 21:26) has every HDMI
fix: drop-out fixes F1–F3/F5 (547ddd4, 0314962), input range (b2eafb6), TX clean-up PLL (48ac034), OREG (d3389ba),
DIAG lite (963d8f6), HDMI OUT on BUFIO/BUFR (84f494b); nothing outside rtl/h264 changed since. Board package
**bt40** (`bt40.tgz` a93f23c6…, pump 5a291411 = bt38's).

**cp39** (the retimed netlist, 9b265f7): **PR and PRr both died in HeAP** (iterations 22 and 15, 54 and 86 min):
"Unable to find legal placement" for a CARRY4 of `enc.core.st_bits` (PRr) / `enc.core.s1f_wp` (PR); ER/ERr never ran.
The same failure as cp36 Pon (`enc.regs.wr_ptr`) and cp33 P1/P2: carry chains of logic with **no floorplan region**
(74 chains, 214 CARRY4 in cp39_dsp; the long ones are `enc.regs` c_frames/c_drop/c_axi/c_aborts/wr_ptr,
`enc.core` st_cycles/st_bits, 8 CARRY4 each; `u_wr.wr_req_addr`, `rd_req_addr` 7) may not take sites held by region
cells, and the strict legaliser had no fallback for them. Pof (seed 1, cp36's netlist) got through by luck.

**cp40** (`make_cp40.sh`): fork branch `cp40-nextpnr` f631bdb2 (the fallback; vendor/nextpnr.md), host binary
`build/nextpnr-cp40/obj`, `--placer-heap-cell-placement-timeout 64`; netlist cp39_dsp; every route growth 0.25 +
box budget + `--tmg-ripup` (rule slow); PA (seed 1), PB (`-r`), PC (`-r`, lut-density 0.70); clocks timed as cp38. Built 08:03: `cp40.tgz` sha256 bc88df31…, host
binary 5ad98e5e… (region matching on cp39_dsp with it: the same labels and audit as with cp35's binary).

### cp40: EB routed, release v0.2; PA/PC died again (host, collected 2026-12-17 ~10:33)
cp40 (`build/results-cp40/`; netlist cp39_dsp = rtl/h264 9b265f7, fork f631bdb2, every route 0.25 + box budget +
`--tmg-ripup`):

| job | result |
|---|---|
| PA (seed 1) | HeAP died (iteration ~23, 39 min): CARRY4 of `enc.core.s1f_wp` (`replace_alu$213387`), 99.8M attempts |
| **PB → EB** (random seed 10096123950424812514) | placed clk_core 88.7, clk_px 199.1, clk_sys 165.5, aclk 103.9; **routed at iteration 53** (21 min): clk_core **77.18**, clk_sys **139.08**, clk_px 172.86, b.tx1 302.11, tclk_buf 611.62, aclk 96.63 |
| PC (`-r`, density 0.70) | HeAP died the same way (`replace_alu$215678`) |

**Why PA/PC still died:** f631bdb2's fallback ran (at the new 100M-attempt timeout) but its nearest-free-fit search
found nothing: a carry cluster needs whole slices' bels free, and with the LUT-density limit nearly every slice
holds a cell, so no empty run existed anywhere. Fix: fork **82ff38f7** (`cp40-nextpnr`): the cluster takes the
nearest run where it fits by moving the single, weak cells there (of any region) and queuing them again (as
`evict_for` does for a flip-flop); host binary build/nextpnr-cp40/obj (052bf4a9…; f631bdb2's kept as
`build/nextpnr-cp40/nextpnr-himbaechel.f631bdb2`).

**EB → release v0.2** (`releases/v0.2/`, tag `v0.2`): bitstream `build/bit/results-cp40-EB/mode_a_top.bit`
(bc18aa3d…; PLL ×8, / 14 = 71.43 clk_core, / 5 = 200 MHz in the FASM), placement xz, board package **bt41**
(c85027e4…, pump 5a291411). EB vs cp38 C25t: clk_core 77.18 vs 77.38, clk_sys 139.08 vs 141.20, b.tx1 302 vs 246;
EB carries the retimed netlist (the old routed limit gone), C25t cp36's.

**cp41** (`make_cp41.sh`, `cp41.tgz` sha256 d4e33585…; binary 82ff38f7): PA (cp40's seed-1 placement that died: the
test of the fix) → EA; S1 (EB + `--router2-slack-order`) and S2 (growth 0.15) on cp40 PB's shipped placement; PD
(`-r`, `--placer-heap-timingweight 20`) → ED; PE (`-r`) → EE. Clocks timed as cp38-cp40; every route `--tmg-ripup`.

### cp41: S1 the best route yet (release v0.21); PA and ED still failed (host, collected 2026-12-17 ~15:18)
cp41 (`build/results-cp41/`; v0.2's netlist cp39_dsp, binary 82ff38f7, every route 0.25 + box budget + `--tmg-ripup`,
clocks timed at 76.92 / 133.33):

| job | iterations | clk_core | clk_sys | clk_px | aclk | b.tx1 | note |
|---|---|---|---|---|---|---|---|
| **S1** (v0.2's placement, + `--router2-slack-order`) | 41 | **78.73** | **139.88** | 173.97 | 98.46 | 309.69 | release **v0.21** |
| S2 (v0.2's placement, growth 0.15) | 76 | 78.09 | 138.54 | 157.75 | 94.53 | 302.11 | clk_px lower |
| PE → EE (`-r`) | 73 | 77.55 | 134.59 | 170.79 | 93.75 | 282.97 | placed 85.0 |
| PD → ED (`-r`, timing weight 20) | 254 (cap) | – | – | – | – | – | placed 79.5, aclk 85.8: legal from it. ~104, never ended |
| PA → EA (seed 1) | – | – | – | – | – | – | HeAP died after 5 chain evictions |

- **S1 / v0.21:** the slack-ordered queue beat EB on the same placement on every clock (clk_core +1.55) and converged
  sooner (41 vs 53). Bitstream `build/bit/results-cp41-S1/mode_a_top.bit` (a6f9df92…; PLL ×8, / 14, / 5 in the
  FASM), board package **bt42** (2ba1f5a7…). S1's clk_core limit (12.70 ns, 9.84 routing): `enc.core.u_wr.b_n`
  (`p_recwr.v:75`, `a_y * fw + a_x` on a DSP at X68 Y129) → the compare at `p_recwr.v:77` (X57 Y115) → hops over X57–112,
  Y108–148 → a CE: `u_wr` has no floorplan region (audit B) and the multiply is the known TODO (a running row-start
  address instead of `a_y * fw`).
- **Timing weight 20 (PD) hurt:** clk_core 79.5 and aclk 85.8 after placement (PB: 88.7 / 103.9).
- **ED never finished:** with `--tmg-ripup` router2 rips up timing-failing nets until iteration 1500; ED was legal
  from iteration ~104 with ~240 failing arcs (targets above the real clocks it could not meet: aclk 90.91 is real),
  ran to run.sh's cap of 250 and wrote nothing. Fork dd7d75f0: `--router2-tmg-ripup-patience N` finishes once the
  routing has been legal N iterations in a row.
- **PA died anyway:** 82ff38f7's eviction placed five chains (moving 1–7 cells each, 100M attempts apiece), then a
  2-CARRY4 chain of `enc.core.u_cb` (`maccmap`, `w_addr`) found no run holding only single cells: at this density most
  LUTs sit in LUT+FF / LUT6_2 clusters. Fork dd7d75f0: the eviction also moves small non-chain clusters (≤ 8 weak cells,
  root queued again), and a region's chain with no free fit gets it too. Host binary 1c7d672c… (82ff38f7's kept as
  `build/nextpnr-cp40/nextpnr-himbaechel.82ff38f7`). Not yet run on the host.

**cp42** (`make_cp42.sh`, `cp42.tgz` sha256 97ab16d1…; binary dd7d75f0 1c7d672c…): every route 0.25 + box budget +
`--tmg-ripup` + `--router2-slack-order` + `--router2-tmg-ripup-patience 20`; PA (seed 1 again) → EA; S3 on cp41 PE's
placement; S4 on cp40 PB's (v0.21's) with growth 0.35; PF → EF and PG → EG (`-r`). Clocks timed as cp38-cp41.

### Area pass (agent C), 2026-12-13

Real-top breakdown (m5 netlist 5b32de4, LUTs attributed to source files through net names and sink
cells: `build/areafix/attr.py`): s1_intra 3,558, s2_ipred 3,433, p_refwin 2,862, s1_sad64 2,825
(two instances), h264_cavlc 2,365, s2_inv 1,751, rx_lane_align 1,560, h264_packer 1,412, mbwriter
1,361. LUT-RAM 2,035 positions. Measured with block synth (`build/areafix/blk.sh`, synth_xilinx
-abc9 as `area.sh`); depth per register group in LUT levels / cells (`build/areafix/lvl.py`) and
B's `build/cavlcfix/wsta.py`.

| commit | change | block delta | gates |
|---|---|---|---|
| 14d3c69 | cap_audio dfifo -> block RAM (`cap_fifo` `BRAM` parameter, default 0) | LUT-RAM positions 196 -> 108, LUT 801 -> 802, FF 1240 -> 1176, RAMB36 +1; LUT levels per group equal or lower (max 10 -> 9) | sim/capture 6/6; broken variant (read address ^ 1) fails cap_audio 7/8 |
| 12c0b93 | s1_sad64 `SAD_DSP` (define, default off): subtractors in 16 DSP48E1 SIMD FOUR12 lanes (combinational), stage 2 in 4 DSP48E1 (A/B/C regs = d1/c1, PREG = q2), `rtl/h264/s1/s1_sad_dsp.v` | per instance LUT 1,427 -> 729, CARRY4 352 -> 136, FF 610 -> 146, DSP +20 (two instances: -1,396 LUT, -432 CARRY4, -928 FF, +40 DSP); default netlist unchanged | RTL with the cells_sim DSP48E1 model and the post-synthesis netlist vs HEAD's s1_sad64 (Verilator, ~1.03M results per seed + corners): 0 mismatches; wrong ALUMODE / ONE48 caught; cocotb p_me, intra with SAD_DSP pass; regress --ab 54/54 |
| 5d4392e | h264_mbwriter topmem -> block RAM, read in S_REC into the RAM latch, t_ctx loaded in S_CTX as before | LUT-RAM positions 116 -> 4, LUT 1231 -> 1215, RAMB36 +1; d_rem -> prep_go cone 9 -> 10 LUT levels, modelled 2.47 -> 2.63 ns (mbx), module worst 3.36 -> 3.23 ns | regress --quick --profile new --ab (with SAD_DSP) 54/54 identical incl. cycles |

SAD_DSP depth (LUT levels / cells): stage 1 2/8 -> 1/4 plus one combinational DSP hop; stage 2
inside the DSP; stage 3 3/6 -> 3/7 (written as two kept row-pair sums under SAD_DSP: the plain
8-operand sum mapped to 4 levels behind the DSP outputs). Toolchain: prjxray zynq7
`segbits_dsp_l.db` has `USE_SIMD_FOUR12` and `USE_SIMD_FOUR12_TWO24`; the fork's `fasm.cc`
(pin 4af8fe5, upstream d68cee19) writes both for FOUR12; OPMODE/ALUMODE are tied pins
(`ZIS_*_INVERTED` vectors); there is no USE_MULT bit in the database. SIMD and ALUMODE 0011
have not run on the board through this flow before: the host route and a board test decide.
`area.sh` takes `CORE_DEFS=-DSAD_DSP` (977af69).

Measured and dropped: rx_lane_align token counters counting to MIN_TOK (7 bits): LUT 457 -> 460..468
per lane (FF -10); yosys already maps the 8-bit saturating counter cheaply. Not done, by the
rules: p_mc mcb/mcr (the read register is the memory's read latch and feeds the pb_data mux),
cap_audio pq_* (asynchronous reads feed the commit subtractors), s2_fifo FWFT FIFOs (need
bypass muxes), p_me cb banks (§4.2), coefbuf f_* (< 48 positions, next to the §4.2 ir copies).
A scan for FFs fed by a gating LUT on a shared control net (`build/areafix/gate_scan.py`) found
only real data muxes: no two-clear waste left on enc_top's scale.

**cp20 netlists (agent C), b554511** (clean worktree; `rtl/top/area.sh TOP=mode_a_top STAGE=synth`,
top.xdc per the hand-over recipe): `build/areafix/cp20_base` (`CORE_DEFS=''`) and
`build/areafix/cp20_dsp` (`CORE_DEFS=-DSAD_DSP`).

| | LUT | FF | CARRY4 | DSP | RAMB36 + RAMB18 | LUT-RAM positions |
|---|---:|---:|---:|---:|---:|---:|
| 6458d20 (before this pass) | 34,697 | 30,815 | 3,717 | 34 | 61 + 6 | 2,035 |
| cp20_base (b554511) | 34,828 | 30,883 | 3,716 | 34 | 63 + 6 | 1,835 |
| cp20_dsp (b554511, SAD_DSP) | 33,968 | 29,955 | 3,284 | 74 | 63 + 6 | 1,835 |

SAD_DSP in the whole top: LUT -860 (less than the block's -1,396: in the fabric version abc
merges part of the subtractors' input logic with the requesters' muxes), CARRY4 -432, FF -928,
DSP +40. 6458d20 -> cp20_base also contains B's CAVLC skid stage and A's capture-side fixes.
Combined regression, b554511 with SAD_DSP (DSP48E1 model) `--ab` a 7b55444 model: 54/54,
identical streams, reconstructions and FRAME lines including cycles
(`build/h264/regress/areafix_b55`).

Future host experiment, not done: the SAD pair adders and stage 3 stay in fabric; a DSP version
of stage 3 needs 8 operands per group (4 q + 4 borrow bits) and a lane adds 3 at most.

**cp19 P0 start registers** (m5 netlist, by cell src and Q net; all clk_px, although the
place_metrics header names clk_core): `slice$270007` (57 of 200) = fe_video `vrst` (fe_video.v
78–87) -> fe_pack sof/hdr_w -> l_push/c_push -> fe_afifo wr -> FIFO BRAM WE, plus fe_pack
registers; `slice$331856` (13) = fe_csc `ld_q` (CE of o/k, 258 FF, with the `ld_nq < 3` select);
`slice$332262` (8) = pts_sync `s2/b[32]` (Gray decode, agent A); `slice$324883` (7) = hdmi_rx_board
`btn_rx_d[0]` -> `rescan` -> rx_lane_align S_LOCK. None is touched by skid2, SAD_DSP or mbwriter.
Proposed (not done): a fe_pack-local video-reset copy; registered ld_o/ld_k strobes in fe_csc;
`rescan`/`clr` registered once in hdmi_rx_board. s2_ipred R: BRAM not recommended (9 read
ports, 8 at constant addresses; the variable one is the P0 picker's, which cannot read a clock
ahead); instead, constant-address words in flip-flops, the variable port as one SDP LUT-RAM
(est. -150..-170 positions, +256 FF).

**cp21 changes (agent C):**

| commit | change | block delta | gates |
|---|---|---|---|
| 406bf3f | fe_csc: registered `ld_o` / `ld_k` load strobes (cp19 P0 `ld_q` start) | LUT 110 = 110, FF -2; o/k enable 1 -> 0 LUT levels (1.04 -> 0.41 ns) | sim/fe csc 5/5, video 10/10; BUGs 1, 2, 3, 21 (new: strobes swapped) caught |
| 8480785 | hdmi_rx_board: `rescan` / `clr` registered once (cp19 P0 `btn_rx_d` start) | +2 FF | elaboration; lane_align_eq 1-8 (no bench instantiates hdmi_rx_board) |
| e933704 | s2_ipred: R's eight constant-address words also in flip-flops (R keeps the one m_vleft port) | LUT-RAM positions 384 -> 216, LUT +11, FF +256; module max 14 -> 13 LUT levels, wsta worst 4.06 -> 4.01 ns | regress --ab 54/54 incl. cycles; intra 4/4; ipred_broken 10/10 caught |
| e5b22ed | cap_audio: avail / fl kept as registers instead of two 29-bit subtractors in front of big / flush / issue (FCLK0 limiter of the wide-region routes) | LUT 802 -> 850, FF +29, CARRY4 +8; wsta worst 4.61 -> 3.98 ns, bq WE 3.94 -> 2.94 ns | sim/capture 6/6 with a SIM invariant check every clock; broken variant (fl off by one at a full block's close) caught by the check, not by the benches without it |

Measured and not taken: edid_proxy `rd` (cp20 P0, 19 paths, clk_sys, ~2 ns slack): vic_ok registered
next to rd costs +38 LUT for no modelled gain (worst 2.71 = 2.71 ns).

**cp24 clk_core worst paths (s2_quant, 32d7332).** cp24 P0, the first placement with DSP timing:
clk_core 45.99 MHz, slack −7.89 ns. 80 of the 200 worst paths run qd_p (DSP P) → shift → clamp →
negate → Da DSP (`s2_quant.v:150`, AREG/MREG, no PREG) → scale step → dq_d (23.2 ns, 21–24 hops).
The current DSP table times A/M registers as combinational, so this adds two real register stages
together. Fix: a Qs stage (shifted values + per-lane nonzero flags from a registered mask
`~0 << sh`) before Qe (clamp, sign, TotalCoeff), and a Db stage (Da product in the DSP P register).
Latency qe_* +1, dq_* +2 clocks.

| check | result |
|---|---|
| wsta, block synth -abc9 (ps) | worst 4467 → 3275; qe_val 4212 → 3021; Da A 4466 → 3275; dq_d 4467 → 2521; tc_acc 3527 → 1567 |
| area (s2_quant block) | LUT 952 → 987, FF 309 → 369, SRL16E 15 → 37, DSP 8 = 8, CARRY4 72 = 72 |
| s2_xform bench | 6/6; new broken variants QSNEG, DBTAG caught (3/3 each) |
| regress --quick --ab (SAD_DSP PACC_DSP), master 441b088 model | streams and reconstructions identical 54/54, all decode clean; cycles differ: mean of the cases' cycles/MB 134.998 → 136.280 (+1.28) |
| crowd_run 1080p, 1 I + 9 P, QP 26 | bytes and reconstruction identical; 128.714 → 129.313 cycles/MB; 1080p60 needs 63.31 MHz (was 63.02) |

The other 120 of cp24's 200 worst paths (p_refwin `l0_y` → `l_ra`, 56; enc_seq `st` → p_refwin
`lb/cb.ad`, 61; h264_core `r_w` → `l_ra`, 3) start and end two register stages apart. They cross the
p_refwin DSPs at lines 387 (AREG/BREG/CREG, no MREG/PREG) and 291 (AREG) through input registers
that are timed as combinational. These are not real FF→FF paths, so they were left for the
per-configuration DSP model.

### cp26 core floorplan (soft regions for the H.264 core)

Why: cp25 P0 (capture in `b.`/`fe.` regions, core free, `-o lut-density=0.72`) stalls in router2 at
~5,000 overused wires and reaches 76.4 MHz `clk_core` after placement. The core's blocks are smeared
over the chip: the window cache's 36 BRAMs sit in columns 19, 48, 59, 93 and 138; S2's `u_ip` and
`u_p.u_mc` sit in the pocket under the PS while `u_x` is above it. Overuse at iteration 20
(`summary/E0-heatmap-iter20.txt`, x across) peaks at x 48–80, y 48–104 and x 24–64, y 104–120. That is
the left edge of the middle band and the corner under the PS7, and it carries traffic between the pocket
and the band. (The `hm_congestion_by_coordinate` CSVs have one row per x, 188 rows.)

Scripts: `rtl/h264/eval/floorplan/` (`index.sh` pickles P0, `blocks.py` census, `plan.py` + `plans.py`
plans and checks, `check.sh` runs the fork up to region matching, `fork_regions.py` reads its log). Scratch: `build/floorplan/` (pickle of P0, check runs).
Nothing here was placed.

**Device (prjxray grid, LUT positions = 8 per CLB tile).** 53,200 positions; cp25 used 34,657 (65 %).
PS7 at X32Y51, with no fabric at x < 53, y < 105. Its interface column is x 50, y 1–103, and cp25 put the
HP masters (`enc.refrd`, `enc.recwr`) at x 53–54, y 1–38. The clock/config hole is x 111–127, y 0–104.
BRAM columns: 19 and 48 (y ≥ 105 only), 59 and 93 (full height), 138 and 167 (y 0–103 is inside the
capture rectangle). DSP columns: 28 and 39 (y ≥ 105), 68, 147, 158. The capture rectangle x 119–183,
y 0–103 has 13,600 positions; `b.`/`fe.` used 6,651 of them in cp25 (49 %).

**Blocks** (cp25 P0; a cell's block comes from its name, else the net it drives, else its neighbours, the
fork's rule; LUT positions as placed; x/y = 10th–90th percentile of the cells):

| block | LUT cells | LUT pos. | FF | CARRY4 | LUT-RAM | BRAM36 | DSP | cp25 x p10–p90 | cp25 y p10–p90 |
|---|---:|---:|---:|---:|---:|---:|---:|---|---|
| u_s1 | 4,738 | 4,080 | 3,884 | 411 | 24 | 2 | 28 | 74–106 | 82–146 |
| u_ip | 4,013 | 3,313 | 1,951 | 370 | 432 | 0.5 | – | 33–70 | 97–148 |
| u_cavlc | 3,000 | 2,565 | 1,633 | 84 | 112 | – | – | 110–172 | 10–146 |
| u_win | 2,568 | 2,393 | 2,821 | 102 | 35 | 36 | 11 | 13–92 | 8–138 |
| u_x.u_inv | 1,865 | 1,640 | 861 | 296 | 192 | 1 | – | 64–102 | 12–117 |
| core glue (`enc.core.*`) | 1,800 | 1,431 | 2,658 | 109 | 102 | 4 | 3 | 23–120 | 13–131 |
| u_p.u_me | 1,868 | 1,365 | 684 | 86 | 764 | – | 1 | 53–119 | 68–149 |
| u_x (s2_xform top) | 1,229 | 1,148 | 667 | 104 | 17 | – | – | 78–102 | 19–137 |
| u_mbw | 1,330 | 1,114 | 699 | 114 | 4 | 1 | – | 102–142 | 28–124 |
| u_pk | 1,285 | 1,098 | 363 | 48 | 56 | – | – | 123–162 | 123–145 |
| u_x.u_fwd | 1,211 | 1,030 | 506 | 170 | 112 | – | – | 57–83 | 9–82 |
| u_x.u_ldc | 928 | 881 | 929 | 54 | 0 | – | – | 73–99 | 21–82 |
| u_x.u_q | 859 | 753 | 188 | 46 | 13 | – | 8 | 83–103 | 8–70 |
| u_cb | 779 | 652 | 769 | 20 | 104 | 1 | – | 74–106 | 6–84 |
| u_p (p_s1 top) | 579 | 484 | 431 | 41 | 0 | – | 1 | 103–132 | 111–150 |
| u_psad | 778 | 483 | 83 | 136 | 0 | – | 20 | 24–64 | 54–110 |
| u_p.u_mc | 548 | 443 | 627 | 63 | 176 | 2 | – | 23–64 | 103–125 |
| u_wr | 452 | 344 | 543 | 54 | 0 | 4 | 1 | 53–106 | 45–106 |
| u_p.u_mvp | 238 | 221 | 149 | 7 | 0 | 4.5 | – | 120–133 | 133–149 |
| u_x.u_ro | 346 | 213 | 8 | 2 | 184 | – | – | 64–74 | 27–82 |
| u_sh, u_x.u_co, u_feed | 412 | 281 | 83 | 25 | 202 | – | – | | |

Outside `enc.core`: `enc.nalwr` 587, `enc.regs` 553, `enc.feeder` 231, `enc.seq` 187, `enc.recwr` 115,
`enc.refrd` 88 positions; `ps.cap` 985.

**Connections** (signal bits, nets of fanout ≤ 2,000, one count per driver block → sink block; core glue
split by register name; full list in `build/floorplan/blocks.tsv`):
- P cluster, the heaviest by far: `u_win` → the core's window muxes, 763; → `ly_data`, 512 → `psad_b`
  512 → `u_psad`; `ly_data` → `u_p.u_mc`, 512; `u_p.u_me` → `psad_a`, 512 → `u_psad`. `u_p` ↔ `u_me` 324,
  ↔ `u_mvp` 220, ↔ `u_win` 78.
- `s2_xform` inside: `u_x` ↔ `u_ldc` 561, ↔ `u_q` 324, ↔ `u_inv` 199, ↔ `u_fwd` 86; `u_inv` ↔ `u_ldc`
  270, → `u_ro` 160.
- Between stages: `s1f` → `u_s1` 128 and → `u_me` 128; `cx1` → `u_s1` 64; glue ↔ `u_ip` 225 (modes,
  `cx2`, MB record); `u_ip` ↔ `u_inv` 84, ↔ `u_fwd` 76, ↔ `u_x` 59; `u_mc` → `u_ip` 68; `u_ro` → `u_ip` 61
  and → `u_wr` 134; `u_co` → `u_cb` 91; `u_cb` → `u_mbw` 195; `u_cavlc` ↔ `u_feed` 79, → `u_pk` 40;
  `u_pk` → `enc.nalwr` 40. `u_s1` talks to nothing else but `u_ip` (19).

**Plans** (`plans.py`; with the capture's `-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103`
and `-o lut-density=0.72` as in cp25; `plan.py --args A|B` prints them):

A (coarse, pipeline stages):

    -o region=enc.core.u_win.:58,0,97,129 -o region=enc.core.u_psad.:58,0,97,129 -o region=enc.core.u_p.:58,0,97,129 -o region=enc.core.ly_:58,0,97,129 -o region=enc.core.psad_:58,0,97,129 -o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_ip.:58,0,122,156 -o region=enc.core.u_x.:58,0,122,156 -o region=enc.core.u_wr.:58,0,122,156 -o region=enc.core.u_cb.:58,0,122,156 -o region=enc.core.u_mbw.:119,104,186,156 -o region=enc.core.u_cavlc.:119,104,186,156 -o region=enc.core.u_pk.:119,104,186,156 -o region=enc.core.u_sh.:119,104,186,156 -o region=enc.core.u_feed.:119,104,186,156 -o region=enc.core.u_arb.:119,104,186,156

B (finer, one region per large block):

    -o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:81,30,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:143,104,186,156 -o region=enc.core.u_feed.:143,104,186,156 -o region=enc.core.u_sh.:143,104,186,156

**Capacities.** "pos." = the region's cells' LUT positions in cp25 P0 against the rectangle's. "cp26 need"
= the fork's bound for the cp26 netlist (two LUT cells per position where they may pair, up to one
each). BRAM and DSP are demand / sites in the rectangle.

| plan | region | rectangle | pos. (cp25) | fill | cp26 need | BRAM36 | DSP |
|---|---|---|---:|---:|---|---:|---:|
| A | P: u_win, u_psad, u_p, ly_, psad_ | 58,0,97,129 | 5,906 / 12,000 | 49 % | 36–60 % | 42.5 / 50 | 33 / 50 |
| A | S1: u_s1 | 0,105,57,156 | 4,101 / 6,400 | 64 % | 42–75 % | 2 / 20 | 28 / 40 |
| A | S2: u_ip, u_x, u_wr, u_cb (encloses P) | 58,0,122,156 | 10,079 / 23,600 | 43 % | 27–50 % | 6.5 / 60 | 9 / 60 |
| A | S3: u_mbw, u_cavlc, u_pk, u_sh, u_feed, u_arb | 119,104,186,156 | 5,029 / 8,000 | 63 % | 41–74 % | 1 / 20 | 0 / 40 |
| B | S1: u_s1 | 0,105,57,156 | 4,101 / 6,400 | 64 % | 42–76 % | 2 / 20 | 28 / 40 |
| B | P: u_win, u_psad, u_me, u_mc, ly_, psad_ | 58,0,97,124 | 5,113 / 11,520 | 44 % | 33–56 % | 38 / 48 | 32 / 48 |
| B | P control: u_p (top, mvp, dec) | 58,95,97,140 | 807 / 4,224 | 19 % | 12–19 % | 4.5 / 18 | 1 / 18 |
| B | forward transform: u_q, u_fwd, u_ldc | 68,0,118,60 | 2,540 / 7,424 | 34 % | 21–41 % | 0 / 11 | 8 / 22 |
| B | u_x (top, inv, ro, co, cdc) | 81,30,118,104 | 3,228 / 6,336 | 51 % | 30–57 % | 1 / 15 | 0 / 0 |
| B | u_ip | 58,105,118,156 | 3,353 / 8,400 | 40 % | 26–48 % | 0.5 / 20 | 0 / 20 |
| B | S3a: u_mbw, u_pk, u_arb | 119,104,150,156 | 2,340 / 4,400 | 53 % | 35–64 % | 1 / 10 | 0 / 20 |
| B | S3b: u_cavlc, u_feed, u_sh | 143,104,186,156 | 2,738 / 4,400 | 62 % | 42–74 % | 0 / 10 | 0 / 40 |

- Overlapping regions are checked together: `plan.py` checks every set of regions against the sites in
  the union of their rectangles. Tightest sets: A BRAM, P alone, 42.5 / 50 (15 % spare); A DSP, P + S2,
  43 / 60; B BRAM, P + u_x, 39 / 48 (19 %); B DSP, P + forward transform in column 68, 41 / 48 (15 %).
- Combined fill: a water-filling estimate spreads each region and the unconstrained cells as evenly as
  the rectangles allow, ignoring connectivity. Both plans come out at 67–70 % in every region, 68 % on
  the device.
- Unconstrained: A 4,162 positions (HP masters, feeder, `nalwr`, `regs`, `idx`, `ps.cap`, the
  remaining core glue such as `s1f`, `s1a_*`, `cx*` and statistics); B 5,154 (adds `u_cb` and `u_wr`).
  x 53–57, y 0–104, next to the PS interface, is left out of every region for them.

**Reasoning.**
- P is bound by its BRAMs. It needs 42.5 BRAM36 and 33 DSPs close together, because its 512-bit buses
  (`ly_data`, `psad_a`/`psad_b`) join the window, both SAD consumers and MC. Only columns 59 and 93 hold
  that many BRAMs within 40 tiles of each other: y 0–129 gives 50 sites, and column 68 gives the DSPs.
  Its own fill therefore stays at ~45 %, and in A the S2 rectangle encloses it to use the slack.
- S1 (intra) is almost self-contained: 128 + 64 bits in, a few dozen out. It needs 28 DSPs, so it gets
  the pocket under the PS (DSP columns 28/39) plus x 53–57.
- The traffic that crossed the corner in cp25 (pocket ↔ band above) is then only S1's inputs and the
  S1 → S2 mode bits. S2 sits right of and below P; S3 sits bottom right, under the capture region,
  next to `u_cb`.
- B splits `s2_xform` into its forward half (with `u_q`'s DSPs in column 68) and the rest, overlapping
  at y 30–60 where the `s2_xform` top talks to both. It also splits S3 into the `u_cb`/`nalwr` side and
  the CAVLC side, and lets `u_wr` (recon to HP) and `u_cb` (S2 → S3) float between their partners.

**Check without placing** (2026-12-15, VM; `rtl/h264/eval/floorplan/check.sh A|B [cp26_dsp|cp25_dsp]`): nextpnr (cp25 fork binary,
`chipdb-…-dspsdf.bin`, cp25's options plus the regions and `-o region-labels`) ran up to `prePlace()`'s
region matching and was stopped at "Creating initial analytic placement".
- On the cp26 netlist (`build/areafix/cp26_dsp/top.json`), both plans: 76,713 of 76,748 cells labelled.
  Every core prefix had all its labelled cells constrained and none already placed (A 16 prefixes, B 19),
  with no region warnings. Per-region counts are in `build/floorplan/fork_regions.txt`. A, for example:
  P 14,103 cells, S1 9,200, S2 19,814, S3 8,850.
- On the cp25 netlist the fork's labels agree with `plan.py`'s emulation on 75,476 of 76,662 cells (A)
  and 75,037 (B). The differences are boundary cells, most of them in `u_p` / `u_me` and `u_ldc` / `u_q`,
  which B splits.

**Expected, and the risks** (on the host, against cp25 P0):
- Through-traffic in the corner under the PS should fall, and so should the long hops: P's window BRAMs
  go from five columns to two, `u_p` → `u_p.u_dec` (cp25's worst `clk_core` paths) lies inside one region,
  and `u_ip` / `u_mc` leave the pocket. P's own 512-bit buses now sit inside the old hot spot, so its
  local demand rises there even as through-traffic falls.
- P is at the 15 % BRAM limit: one more BRAM in `u_win`/`u_p` needs y 0–134.
- Everything runs at ~68 % combined: little room beyond the 0.72 density target. S1 (64 % placed,
  up to 75 %) and S3 / S3b (62–63 %, up to 74 %) are the tightest.
- `u_pk` → `enc.nalwr` → HP: S3 is ~150 tiles from the HP ports (one 40-bit stream).
- Placement time: with a region the capture alone took 260–584 s in HeAP, against 142 s without
  (A2/A3 above, `46c629a`).
- B constrains more and may over-fit; A leaves S2's internal arrangement to the placer.
