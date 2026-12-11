# Phase 5 results

## F1: PL side: S_AXI_HP0, capture engine, capture top (2026-12-11)

Interface contract: [docs/capture-interface.md](../capture-interface.md), C header
`sw/pump/capture_regs.h`. RTL in `rtl/ps7/`, benches in `sim/capture/`.

### F1a: S_AXI_HP0 probe

First use of an HP port in the open flow (PLAN.md §5/§6).

- `ps7_axi.v`: thin PS7 wrapper, as `ps7_gp0.v` (Gate A, unchanged) plus S_AXI_HP0 write
  channels and IRQF2P[0]. SAXIHP0ACLK = FCLK0 through the same BUFG as GP0, so the register
  block, the HP0 master and (in the capture top) the audio FIFO's read side share one 100 MHz
  domain. AWSIZE 2'b11 (the PS7 primitive's field is 2 bits), AWBURST INCR, AWLOCK/AWQOS 0,
  read channels tied off (ARVALID 0, RREADY 1), RD/WR ISSUECAP1EN 0.
- `gp0_split.v`: GP0 address splitter (one transaction per direction at a time; cascadable):
  Gate A's `ps7_regs` keeps 0x40000000 (and the rest of the window), 0x43C0xxxx goes to the
  Phase 5 blocks.
- `ps7_hp0_probe_top` = Gate A + `hp0_probe` (pattern burst writer, 0x43C01000) + the capture
  engine `cap_audio` (0x43C00000) fed by `cap_testsrc` (synthetic audio in aud_fifo's
  format) + a static HP0 owner mux. Runs without HDMI, so pump's capture code can be tried on
  it (`HP0P_*` in capture_regs.h).

**Open-flow findings (nextpnr-xilinx / prjxray):**
- No problem with the HP port pins. nextpnr-xilinx ties every PS7 input the design leaves
  unconnected to GND ("Tieing unused PS7 inputs to constants", `xilinx_place.cc`; MIO/DDR/
  TEST/DEBUG pins skipped), so only the used HP0 write channels need wiring; constant inputs
  (AWSIZE, AWBURST, IDs) route from the constant network.
- SAXIHP0ACLK from FCLK0's BUFG is accepted and timed with the `aclk` domain (FCLK0 is not
  in the XDC: timed at the build's default 100 MHz).
- Yosys' PS7 cell (`cells_xtra.v`): 2-bit AWSIZE, 6-bit HP IDs; SAXIHP0WCOUNT/WACOUNT (AFI
  FIFO levels) usable (probe AFI register).
- PS side: the vendored ps7_init writes **no AFI register** (its AFI sections are empty) and
  needs no change for HP0: AFI0 stays 64-bit (WRCHAN_CTRL 32BitEn = 0), DDRC write-port
  priorities equal (0x3FF), post_config enables the level shifters and releases the FPGA
  resets.

Build (seed 1): `aclk` (FCLK0) 114.53 MHz (PASS at 100), sysclk PASS; 4466 LUT, 2223 FF,
354 CARRY4, 2 BUFGCTRL, PS7. Bitstream sha256 e81da3c5…0e33.

**Board run** (`jtag/bringup.sh hp0`, run by the orchestrator over JTAG; log
[data/p5-hp0-probe.txt](data/p5-hp0-probe.txt)):

| Check | Result |
|---|---|
| Gate A ID / version, probe and capture magic | ok; FCLK0 99.69 MHz |
| PS state | LVL_SHFTR_EN 0xF, FPGA_RST_CTRL 0, DDRC mode 1; AFI0 WRCHAN_CTRL 0x00000F00 (64-bit), WRCHAN_ISSUINGCAP 7; TZ_DDR_RAM 0 |
| T1 1 beat / T2 64 × 16 beats / T3 37 × 4 / T4 100 × 1 | PASS; 741 / 595 / 376 MB/s, no AW/W stalls |
| T5 AWCACHE 0 | PASS, 709 MB/s |
| T6 AWPROT non-secure | every B DECERR, nothing written, guard intact (below) |
| T7 8192 × 16 beats (1 MiB) | PASS, **753 MB/s** (94 % of 64 bit × 100 MHz) |
| capture engine, synthetic 48 kHz, 1 s, 1 MiB ring | PASS: 250 entries, every word exact, 0 drops/errors/stalls |
| capture engine at 1 word/clock, 64 KiB ring not released | PASS: 42 entries exact, 26053 blocks dropped and counted |
| refill after release | PASS: first entry disc = 1, dropped = 255 (saturated), 42 entries exact |

**Non-secure writes are rejected:** ps7_init leaves `TZ_DDR_RAM` (0xF8000430) = 0, all DDR
secure, so the DDRC answers HP0 writes with AWPROT[1] = 1 by DECERR and writes nothing.
`cap_audio` forces AWPROT[1] = 0; T6 now expects exactly this rejection (PASS when clean).

After this run, reloading a PL-only bitstream without pre_config wedged CPU debug until a
power cycle (docs/board/pynq-z1.md); `bringup.sh hp0`/`capture` pre_config before loading
and print a reminder.

### F1b: capture engine (`cap_audio`)

Contract: the interface document. Implementation notes:
- Block accounting at the header: a block is accepted whole only if the ring has room for a
  maximum block (193 words + 2 margin for the registered space test) beyond the unreleased
  data and the index has room; otherwise it is skipped whole and counted. Free-running byte
  counts, so full and empty are never ambiguous.
- Data path: registered push into a 64 × 64 data FIFO (`cap_fifo`, FWFT, registered RAM
  read); `s_ready` from a registered level, 4 words early. Bursts up to 16 beats, never
  crossing a 128-byte line of the ring offset (so never 4 KiB: RING_BASE 4 KiB aligned, size
  a power of two), issued when the line's data is in the FIFO or to flush a closed block; up
  to 8 outstanding; W may lead AW.
- Commit: a 32-entry pending queue (distributed RAM) holds closed blocks until the B responses
  cover their last word, then the entry goes to the 512-entry index FIFO (block RAM). Write
  errors flag every block overlapping a failed burst.
- Soft reset waits until no burst is outstanding (never cuts an AXI transaction).
- Explicit pop (IDX_POP) rather than pop-on-read: debugger reads are harmless.
- PTS_LO/PTS_HI: the 90 kHz PTS (hdmi_audio's `pts90k`, Gray code → `pts_sync` into FCLK0)
  for pump's PCR (F2 request); reading LO latches bit 32.

### F1c: capture top (`hdmi_capture_top`)

`hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(1))`:
- `hdmi_audio #(.CAPTURE_OUT(1))`: the audio FIFO's read side runs on FCLK0 and is exported
  (m_valid/m_data/m_ready) instead of feeding the D3 capture RAM (left out: −32 RAMB36);
  its Gray PTS is exported too. Default 0: `hdmi_passthrough_top` is unchanged.
- `ps7_capture.v`: `ps7_axi` + `gp0_split` (Gate A regs at 0x40000000, capture engine at
  0x43C00000) + `cap_audio` + `pts_sync`.
- The only connection from the capture tap to the PS is the audio FIFO (Gray-pointer CDC
  sysclk → FCLK0); the repeater/TMDS path is untouched.

Timing fixes (RTL only, seed 1; the first capture-top build failed three clocks:
FCLK0 95.6, sysclk 119.4, pixel 147.5 MHz):
- `cap_audio`: pending-queue head (LUTRAM) → 29-bit "B responses cover the block" compare
  → index BRAM write enable (9.9 ns). The commit decision and the entry are registered; the
  push follows a clock later (at most one entry per two clocks).
- `edid_proxy` (sysclk): commit loop `outm` LUTRAM read → checksum/Fletcher adders (8.4 ns).
  `outm` read registered, the commit runs its address one byte ahead (one extra state
  `M_CM1`); served EDIDs unchanged (`edid_proxy` bench 10/10).
- `aud_cdc` (pixel): write pointer → fill compare → LUTRAM write enable (6.8 ns). `full` is
  registered from the next-state fill level (same capacity); `aud_cdc` bench 2/2.

| Clock | `hdmi_capture_top` | Required |
|---|---|---|
| Recovered pixel clock (`aud.a.clk_px`) | 160.13 MHz, PASS | 148.5 MHz |
| sysclk (`aud.a.clk_sys`) | 131.10 MHz, PASS | 125 MHz |
| FCLK0 (`aud.a.clk_rd`: GP0, HP0, audio FIFO read side) | 120.69 MHz, PASS | 100 MHz |
| raw TMDS clock counter (`rxp.tclk_g`) | 300.03 MHz, PASS | 148.5 MHz |
| TCK USER1 / USER2 | 558.66 / 443.26 MHz, PASS | 100 MHz |

Utilisation: 17426 LUT (32 %), 12903 FF, 1003 CARRY4, RAMB36 4 + RAMB18 1 (the D3 capture
RAM's 32 RAMB36 are gone), 8 BUFGCTRL, 2 MMCM, 2 BSCAN, PS7. Bitstream (2aeca90, the one run
on the board) sha256 a195e849…0767.

**hdmi_passthrough_top with these changes** (its netlist changed: `edid_proxy`, `aud_cdc`)
then missed timing (sysclk 114.0, pixel 145.4 MHz): `edid_proxy`'s commit loop still had the
two chained Fletcher adders after the registered read, and `rx_mode_detect` took the
decoder's tap hsync from across the die (1.5 + 0.9 + 2.0 ns routing). Fixed in RTL:
- `edid_proxy`: the Fletcher pair is pipelined (byte → `cm_q`, h1 += a clock later, h2 += h1
  the clock after; state `M_CMH` waits for the pipeline before taking the hash). Same hash
  values; `edid_proxy` bench 10/10.
- `rx_mode_detect`: inputs (de, hsync, vsync) registered first; every measurement is delayed
  by the same clock, so the values are unchanged (`rx_chain`, `repeater` benches).

| Clock | Phase 4 (b41bd8e) | `hdmi_passthrough_top` now | `hdmi_capture_top` now | Required |
|---|---|---|---|---|
| pixel | 152.18 | **150.40, PASS** | **158.83, PASS** | 148.5 |
| sysclk | 126.04 | **129.68, PASS** | **129.00, PASS** | 125 |
| FCLK0 | - | - | **112.38, PASS** | 100 |

`hdmi_passthrough_top`: 15322 LUT, 12316 FF, 822 CARRY4, 34 RAMB36 + 1 RAMB18, sha256
ba3a4533…6bf1. `hdmi_capture_top` (rebuilt with these two fixes; not yet on the board, the
board run above used a195e849): 17553 LUT, 12907 FF, 4 RAMB36 + 1 RAMB18, sha256
f6cb926a…21b0. The passthrough path itself (repeater, TMDS) has no RTL change.

### Simulation (`sim/capture/run.py`)
| Bench | Tests | Result |
|---|---|---|
| `cap_audio` (index 512) | `registers_and_defaults` (incl. PTS latch), `stream_exact` (60 random blocks, gaps, 30 % AW/W stalls, B latency 0-30), `back_to_back` (1 word/clock, 50 % stalls), `ring_wrap` (4 KiB ring, 24 wraps), `full_ring_drops` (ring full: 20 then 306 blocks dropped whole, count saturating at 255, offsets), `index_overflow` (depth + 40 blocks never popped), `write_errors` (SLVERR/DECERR bursts: flags exactly on the overlapping blocks), `reset_and_disable` (soft reset with bursts outstanding, disable mid-block, skipped words, oversize block) | 8/8 pass |
| `cap_audio_idx16` | the same with a 16-entry index | 8/8 pass |
| `hp0_probe` | GP0 map through both splitters, pattern bursts (1/4/16 beats, error responses), throughput (64 × 16 beats in 1089 clocks unstalled), capture engine with `cap_testsrc` at full rate | 3/3 pass |
| `capture_e2e` | `hdmi_tx_core` (tone) → lanes → `hdmi_rx_core` + repeater → `hdmi_audio #(.CAPTURE_OUT(1))` (FIFO read side on a 99.7 MHz aclk) → `cap_audio` → HP model (30 % stalls) in a 4 KiB ring, driven over GP0 like pump: 6 entries (47, 193 × 4, 13 words), 826 tone samples exact and in order, IEC flags by frame, seq consecutive, PTS spacing exact, ring wrapped | 1/1 pass |

The AXI3 slave model checks AWLEN ≤ 15, 8-byte alignment, no 4 KiB crossing, WLAST on the
last beat only and full strobes; W may arrive before AW; random AW/W stalls, B latency,
error injection.

HDMI benches after the `hdmi_audio`/`aud_cdc`/`edid_proxy`/`rx_mode_detect` changes:
`edid_proxy` 10/10, `edid_i2c` 1/1, `aud_cdc` 2/2, `aud_fifo` 3/3, `rx_chain` 2/2,
`repeater` 1/1, `rx_clock_ctrl` 1/1, `audio_e2e` 2/2 (on the final RTL), plus
`capture_e2e` 1/1 and `cap_audio`/`cap_audio_idx16`/`hp0_probe` as above.

### Board run: capture top (2026-12-11, run by the orchestrator; [data/p5-exit/](data/p5-exit/))

Bitstream a195e849… (2aeca90), source: the AMD NUC playing music at 1080p60, 44.1 kHz.
- `jtag/bringup.sh capture 2`: Gate A and capture magic ok; PTS-now 89971 Hz over 1005 ms;
  audio 1.0 s after the load; 2 s captured: 460 blocks, 88255 frames, fs code 2 (44.1 kHz),
  audio FIFO drops 0, ECC 0, parity 0, drop_ring 0, drop_idx 0, axi_err 0, skip 112 (the
  rest of the block open when capture was enabled: expected). WAV: real music (RMS −40 dB).
- The checker first said FAIL on PTS steps 390/393 vs 391.8 expected (±1 allowed): real
  sources send audio packets in blanking bursts, ±2 ticks (±22 µs) of arrival jitter. Now
  checked as each step ±4 ticks plus the rate over the whole capture ±0.1 %: on that log
  rate 1.000011 × nominal, largest step deviation 1.8 ticks → CAPTURE PASS.
- pump (`source=pl`) on this design + `mirrorctl record`, 20 s of the NUC's audio in rtx mode
  with 1 % injected loss: 7601 of 7601 datagrams delivered, FLAC/MKV 44.1 kHz 24-bit 20.002 s.
  **Phase 5 exit met** (details in data/p5-exit/README.txt).

### Board procedure: capture top
```
source pynq/env.sh
rtl/hdmi/build.sh hdmi_capture_top          # if build/hdmi/hdmi_capture_top/*.bit is missing
jtag/bringup.sh capture 2 build/jtag/cap    # source playing audio into HDMI IN
ffprobe build/jtag/cap.wav
```
ps7_init with DDR (after pre_config) → load → post_config → `jtag/capture.tcl cap_run`:
PTS-now rate check, wait for decoded audio (IN_WORDS rising; up to 30 s: the design drops the
source HPD for 1 s after configuration), soft reset, capture 2 s (index depth 512 = 2.0 s at
48 kHz), read every entry and the ring over the AHB-AP into `build/jtag/cap.log`, then
`jtag/capture_wav.py`: entries contiguous, ring header = index header, seq consecutive,
fs code constant, PTS steps = samples × 90000 / fs (±4 ticks) and the rate over the
capture (±0.1 %), no PL drops/errors, `disc` only on
the first block; writes `cap.wav` (24-bit stereo) and prints `CAPTURE PASS/FAIL`.
Afterwards: pre_config or power-cycle before any PL-only bitstream.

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
