# Phase 7: area of the capture design (`hdmi_capture_top`)

Investigation for the mode A area problem (07-results.md, "Area: combined design"): the
combined bitstream needs ~88 % of the LUT positions, and the capture design is 13,774 of
them (25.9 %). This note measures where the capture design's area goes and what can be cut.
**Nothing in `rtl/` was changed.** Prototypes live in scratch copies under `build/cap_area/`.

Tools: `rtl/hdmi/tools/area/cap_area.sh` (flat synth, per-module synth, optional pack-only +
`lut_sites.py`) and `cap_area.py` (per-instance table); see the README line there.
yosys 0.71+ `synth_xilinx -abc9`; nextpnr = the fork binary in `pynq/opt/bin` (sha256
4f2ea851…, pack-only); positions = `lut_sites.py` upper bound, which tracked placement
closely before.

## 1. Where the area goes

Per instance, yosys with `keep_hierarchy` on the blocks below and everything else
flattened into them (`build/cap_area/hdmi_capture_top/breakdown.txt`). Kept boundaries
stop unused-output pruning, so this sums to 10,949 LUT against 10,477 flat.

| instance | LUT | LUT-RAM (eq.) | FF | CARRY4 | what it is |
|---|---:|---:|---:|---:|---|
| `rx_lane_align` ×3 | **3,075** | 0 | 1,815 | 120 | bit/word alignment + IDELAY eye scan, per lane |
| `aud_jtag` | **1,636** | 0 | 1,685 | 6 | USER2 JTAG status register (1,536 bits) + capture-RAM readout |
| `hdmi_audio` own (snapshots) | 68 | 0 | **1,391** | 0 | the 1,536-bit status snapshots for `aud_jtag` |
| `hdmi_pkt_parse` | 1,128 | 0 | **2,336** | 107 | audio samples, ACR → fs; **also** CS blocks, AVI/AIF copies, counters |
| `edid_proxy` | 1,120 | 64 | 737 | 109 | monitor EDID read + filter (incl. `ddc_master`) |
| `cap_audio` | 858 | 196 | 1,175 | 195 | HP0 ring writer, index FIFO, GP0 registers |
| `xil_bscan` USER1 | 578 | 0 | 1,153 | 0 | 576-bit JTAG status/ctrl register |
| `hdmi_pkt_ecc` | 540 | 0 | 786 | 68 | packet framing + BCH correction |
| `rx_decode` | 338 | 0 | 178 | 31 | capture tap decode (RGB, islands) |
| `aud_fifo` | 280 | 44 | 461 | 43 | audio block FIFO (2 RAMB36) |
| `rx_clock_ctrl` | 213 | 1 | 223 | 34 | RX MMCM class / DRP supervisor |
| `rx_deskew` | 166 | 0 | 330 | 8 | lane deskew (8-deep delay lines) |
| `edid_i2c`, `frame_crc`, `gp0_split`, 2× `pts_sync`, `ps7_regs`, `aud_cdc`, `pts90k` | 151 / 151 / 100 / 152 / 66 / 73 / 53 | | | | |
| `hdmi_rx_board` own | 102 | 0 | 634 | | USER1 snapshot (512 FF), LED/HPD counters |

Whole design, flat: **10,477 LUT + 372 LUT-RAM eq., 12,907 FF, 878 CARRY4**; packed
14,439 SLICE_LUTX cells, **13,774 positions** (3,637 of them carry positions).

Findings:
- **About half of the design is JTAG bring-up status.** USER1 (576-bit shift + ctrl, a
  512-bit snapshot, 6 × 32-bit symbol error counters) and USER2 (1,536-bit shift, ~1,500
  FF of snapshots, and everything in the decoder that only feeds them: IEC 60958 channel
  status accumulation and copies, AVI/Audio InfoFrame copies and checksum shifter, 19
  packet counters, a second `pts_sync`). Neither `sw/pump` nor `mirrorctl` reads any of it;
  only `sw/jtag/hdmi_status.py`, `sw/jtag/audcap.py` and `jtag/*.tcl` do.
- **`rx_lane_align` is the biggest functional block** (1,019 LUT per lane flat). Not the
  ten parallel TMDS classifiers (~190 LUT per lane: forcing `invalid` to 0 gives 831), but
  the 320-bit eye map: `gd[tap] <=` with a variable index is synthesised as a per-bit
  D-mux on 320 FFs, and the search loads a 32-bit row from it through a 10:1 × 32 mux.
- The pump reads only CTRL/STATUS/RING_*/RD_PTR/IDX_*/MAGIC/VERSION of the capture
  engine. The six 32-bit statistics counters and FILL (used by `jtag/capture.tcl` only),
  and Gate A's `ps7_regs` at 0x40000000 (never touched by the pump), are bring-up too.

## 2. Candidates

Savings are in LUT positions (`lut_sites.py` upper bound, pack-only) where prototyped,
otherwise estimated from the yosys numbers.

### (i) Debug, test and bring-up logic

| # | candidate | evidence | saving | risk |
|---|---|---|---|---|
| i1 | USER2 audio JTAG: `aud_jtag`, `xil_bscan_port`, the snapshots, and (pruned with them) CS/AVI/AIF copies, packet counters, FIFO statistics, the status `pts_sync` | only `sw/jtag/*` reads it | **prototyped with i2–i4: −4,246 positions** (−3,190 LUT, −6,224 FF, −280 CARRY4) | none for function; loses JTAG audio diagnostics |
| i2 | USER1 status: `xil_bscan` 576, 512-bit snapshot, 6 × 32-bit error counters + `e_prev` | only `hdmi_status.py` | (in the line above) | LED3 error blink kept, from a 1-bit per-clock error flag; BTN0/1/2 still work; JTAG rescan/clear/EDID re-read commands go |
| i3 | `frame_crc` | diagnostic only | (in the line above) | none |
| i4 | everything is behind one `DEBUG` parameter in the prototype (`hdmi_rx_board`, `hdmi_audio`); the bring-up tops keep `DEBUG=1` | | | build option, not a function change |
| i5 | `cap_audio` statistics (DROP_RING/IDX, SKIP, BLOCKS, AXI_ERR, IN_WORDS, FILL read 0) and Gate A `ps7_regs` (GP0 split collapsed) | pump reads none of them | **prototyped: −350 positions** (−127 LUT, −390 FF, −56 packed CARRY4) | `jtag/capture.tcl`'s statistics line would read 0; in the combined design the split stays for the core's registers |

Notes: in the prototype the removal of `frame_crc` also let yosys prune the RGB decode
and `rx_mode_detect`, which mode A's colour converter will use. The final variant (P4)
keeps them alive with a register sink; they cost ~160 positions, already included in
the totals below.

### (ii) Same function, cheaper

| # | candidate | evidence | saving | risk |
|---|---|---|---|---|
| ii1 | **eye map in LUT-RAM**: `rx_lane_align` stores good[offset][tap] in ten 32×1 RAMs (written at `tap` while counting, read at `sp` while searching), no 32-bit row register | per lane 1,019 → 503 LUT + 40 LUT-RAM, 605 → 259 FF | **prototyped with ii2: −1,439 positions**; ii1 ≈ −1,400 | passthrough-relevant block (alignment). Checked: cocotb `rx_chain`, `repeater`, `island_e2e` pass; a cycle-by-cycle equivalence bench (orig vs new, every output, lock + rescan + relock, 7 seeds × 120k clocks) has 0 mismatches |
| ii2 | **deskew delay lines in SRL16E** (stage 0 stays a flop, stages 1–7 one SRL16E per bit at address delays−1), thin `xil_srl16` wrapper | 165 LUT/330 FF → 99 LUT + 33 SRL/102 FF | ≈ −33 positions, −228 FF | on the repeater's data path: SRL clock-to-out (~1.5 ns more than a flop) at 148.5 MHz must be checked in P&R; benches pass |
| ii3 | one address for the eye-map RAM (`tap` or `sp`, never both at once) | 543 → 507 LUT-eq per lane | prototyped in P4, ≈ −108 positions | as ii1 (equivalence bench 4 seeds, 0 mismatches) |
| ii4 | RAM32X1S instances instead of yosys's RAM32M for the 1-bit eye map | 30 RAM32M = 120 positions | est. −90 | none (wrapper instance) |
| ii5 | narrow counters: `rx_clock_ctrl` `wcnt`/`t` 32 → 17 bits, `tmds_khz`, LED `hb`/`errwin`, `hpd_low`, lane `t` | 1 position + 1 FF per bit | est. −60 to −100 | low |
| ii6 | keep only the AVI fields mode A needs (colour space, Q/YQ range, VIC ≈ 12 bits) instead of the 248-bit copy, when the colour converter is wired | PLAN §4 needs AVI Y/Q only | avoids ~250 FF + checksum shifter coming back | none |

Checked and **not** a saving: rewriting the TMDS legality test as an 8-input function
(the table is invariant under complement and under flipping bits 9 and 8 together):
abc already finds an equivalent mapping (210 vs 201 LUT for 10 classifiers).

### (iii) Would change function (user decides)

| # | candidate | estimate | what changes |
|---|---|---|---|
| iii1 | replace `edid_proxy` with the fixed `edid.hex` | −1,100 LUT, −700 FF, ~−1,250 positions, −0.5 BRAM | the source no longer sees the monitor's own modes/audio; or move the filter to the pump (DDC by bit-bang over GP0), which ties source HPD to software being up |
| iii2 | lane aligner scans one bit offset at a time (one classifier + token counter per lane instead of ten) | ~−800 positions | eye scan ~10× longer (~140 ms per lane at 1080p60 instead of ~14 ms) |
| iii3 | fs from ACR N (standard N table) or channel status instead of the serial N·kHz/CTS divider | ~−150 to −200 | non-standard N values no longer classified |
| iii4 | packet ECC detect-only (drop single-bit correction) | ~−200 | corrected packets become dropped samples |
| iii5 | reduced JTAG status (e.g. 64 bits: lock, mode, fs, error flags) instead of none | costs ~+150 over (i) | keeps some board visibility; an alternative is a few GP0 status words printed by the pump |

## 3. Totals

| variant (`build/cap_area/…`) | LUT | LUT-RAM eq. | FF | CARRY4 (packed) | positions | % of 53,200 |
|---|---:|---:|---:|---:|---:|---:|
| baseline `hdmi_capture_top` | 10,477 | 372 | 12,907 | 1,003 | 13,774 | 25.9 |
| P1 = i1–i4 (`DEBUG=0`) | 7,287 | 363 | 6,683 | 693 | 9,528 | 17.9 |
| P2 = P1 + ii1 + ii2 | 5,708 | 516 | 5,417 | 690 | 8,089 | 15.2 |
| P3 = P2 + i5 | 5,581 | 516 | 5,027 | 634 | 7,739 | 14.5 |
| **P4 = P3 + ii3, video tap kept** | **5,559** | **516** | **5,263** | **653** | **7,793** | **14.6** |

**Without changing function: −5,981 positions (−43 %), from 25.9 % to 14.6 % of the
device**, FF 12,907 → 5,263; ii4/ii5 would add ~−150 to −190. Applied to the combined
draft (46,719 upper bound, 87.8 %) that is **~40,700 (~76.6 %)**: necessary but not enough
on its own against the ~60 % the router manages; iii1 + iii2 would give ~−2,000 more
(~73 %). Most of the remaining capture area is functional: lane alignment ~1,450 LUT,
audio decode ~1,370 LUT (963 island decoder + FIFOs), EDID proxy ~1,100, capture engine
~850.

Prototype diffs: `build/cap_area/p4_hdmi.diff`, `p4_ps7.diff`; benches in
`build/cap_area/p2/sim/hdmi` (scratch `run.py` with `xil_srl16.v` and an SRL16E model).

## 4. Notes for the combined design

- **MMCMs 3 → 2:** `msys` exists only for the IDELAYCTRL's 200 MHz and has two unused
  outputs. The core's `mcore` (sysclk, DIVCLK 5, MULT 43, VCO 1075 MHz, /15 = 71.67 MHz)
  can be `msys` itself: same VCO, CLKOUT0_DIVIDE_F 5.375 = 200.0 MHz, CLKOUT1 15 =
  71.67 MHz. That also removes the two sysclk MMCMs sharing one input pin.
- **BUFGs:** with `DEBUG=0` the two BSCAN TCK clocks go: 8 → 6 in the capture design
  (RX x5/x1, the TMDS /16 measurement clock, 200 MHz, FCLK0, sysclk).
- **Carry chains:** even in P4, 2,324 of 7,793 positions are carry positions, 1,694 of them
  LUT1 feed-throughs on S (counters and pointer arithmetic: `cap_audio`'s 32-bit
  pointers, timers, PTS). Each costs a position whether in a carry chain or not, so this
  is not waste in itself, but every unneeded counter bit is one position.
- Nothing in the capture design is shared with the core; the 1 RAMB18 + 4 RAMB36 are the
  audio FIFO (2), the capture engine's index FIFO (2) and the EDID serve RAM (0.5).

## 5. Recommendation

1. **Add a `DEBUG` parameter** (default 1 for the bring-up tops, 0 for `hdmi_capture_top`
   in mode A) gating USER1, USER2/`aud_jtag`, `frame_crc`, the error counters, the
   capture statistics and Gate A: −4,600 positions, no function change, very low risk.
   Decide whether a small status path (iii5) should replace the JTAG chains.
2. **Eye map in LUT-RAM** (ii1 + ii3, then ii4): −1,500 positions; touches the
   alignment logic, so run the full `sim/hdmi` benches and a board passthrough check.
3. ii2 (SRL deskew) only after a P&R timing check of the repeater path; merge `mcore`
   into `msys`.
4. If still short: iii1 (static EDID or pump-side filter) is the biggest remaining single
   item.

## 5a. iii5 decided: GP0 status words (closure plan A5)

Four status words in the capture engine's register block (`STATUS_GP0`, 0x43C00058-64:
lock flags, lanes, mode, TMDS kHz, error flags), not a reduced JTAG chain. Measured
+39 LUT, +181 FF (yosys, capture engine with and without). Reasons and how to read
them: docs/phases/07-results.md "A5", docs/capture-interface.md "HDMI_ST".

## 6. Implemented (production RTL)

Adopted: i1–i5 behind `DEBUG`, ii1 + ii3 in `rx_lane_align`, the `msys`/`mcore` merge.
Not adopted: ii2 (SRL deskew: on the repeater's data path, timing unchecked), ii5, ii6,
(iii). Function unchanged.

- **`DEBUG`** (`hdmi_rx_board`, `hdmi_audio`, `ps7_capture`; `cap_audio` `STATS`): default
  1, so every bring-up top is unchanged. Checked: the coarse yosys netlist (`synth -run
  :fine; opt -full`, `stat -width`) of `hdmi_rx_top`, `hdmi_passthrough_top` and
  `hdmi_capture_top` is identical to 73bb940; after `synth_xilinx` FF, CARRY4 and BRAM are
  identical and the LUT count moves by abc noise only (capture top 10,477 → 10,475).
  `DEBUG = 0` (mode A): what i1–i5 list goes; the LED3 error blink comes from a registered
  per-clock flag (`hdmi_rx_core.err_any`), BTN0–2 stay; the video tap and the mode
  detector are exported as `vid_*` ports for the colour converter. Register effects:
  docs/capture-interface.md, "Mode A build". `sw/pump` reads none of the removed registers.
- **Eye map** (`rx_lane_align.v`, both DEBUG settings): one 32 × 10 memory `gm[tap]`
  (all ten offsets written together at the window end, one address: `tap` while
  counting, `sp` while searching). yosys maps it to 2 RAM32M per lane (8 positions)
  instead of P4's ten 1-bit memories (10 RAM32M, 40 positions). ii4 (RAM32X1S) was tried
  instead: the fork's packer has no RAM32X1S path (`pack_dram.cc`), and RAM32X1D with SPO
  only would take 10 positions, so the 10-bit memory is the smallest.
  Equivalence: `sim/hdmi/lane_align_eq.sh` (new; old module kept as
  `sim/hdmi/tb/rx_lane_align_ref.v`), every output compared every clock, reset during
  the first scan, lock, `rescan`, bit slip → monitor rescan, relock, narrower eye:
  **8 seeds × 160k clocks, 4 locks each, 0 mismatches**; a mutant (search reads offset 0
  only) fails at the first lock. All `sim/hdmi/run.py` benches pass.
- **MMCMs** (`MSYS_CORE = 1`, used by `rtl/top/mode_a_draft_top.v`): `msys` at DIVCLK 5,
  MULT_F 43 (PFD 25 MHz, VCO 1075 MHz; −1 range 600–1200 MHz, PFD 10–450 MHz),
  CLKOUT0_DIVIDE_F 5.375 (fractional, 1/8 steps, allowed on CLKOUT0 only; 43/8) =
  200.0 MHz, CLKOUT1_DIVIDE 15 = 71.67 MHz on `clk_core` (BUFG). The 200 MHz drives only
  the IDELAYCTRL (IDELAYE2 `REFCLK_FREQUENCY` 200.0; tolerance ±10 MHz): exact. The fork's
  FASM writer has the fractional CLKOUT0 encoding (`fasm.cc` `write_mmcm_clkout`; CLKOUT5
  then carries the fraction, unused here). `mcore` is gone; the XDC needed no change.

Results (yosys `synth_xilinx -flatten -abc9`, fork nextpnr `--pack-only`, sha256
4f2ea851…; positions = `lut_sites.py` upper bound, T1 = nextpnr's lower bound):

| design | LUT positions (upper) | T1 lower | LUT (flat) | FF | CARRY4 (packed) | BRAM36 eq. | MMCM | BUFG |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `hdmi_capture_top` 73bb940 | 13,774 (25.9 %) | 8,218 | 10,477 | 12,907 | 1,003 | 4.5 | 2 | 8 |
| `hdmi_capture_top` now (DEBUG=1, eye map only) | 12,242 (23.0 %) | 7,236 | 8,945 | 11,854 | 994 | 4.5 | 2 | 8 |
| **mode A capture** (`cap_modea_top`: DEBUG=0, MSYS_CORE=1, tap sink) | **7,733 (14.5 %)** | **4,832** | 5,615 | 5,506 | 657 | 4.5 | 2 | 6 |
| combined draft, before (rtl/h264 b610d7d) | 46,719 (87.8 %) | 28,199 | | 34,839 | 4,008 | 61 | 3 | 9 |
| **combined draft now** (same core) | **40,386 (75.9 %)** | **24,674** | | 27,438 | 3,664 | 61 | 2 | 7 |

Capture design −6,041 positions (−44 %); P4's 7,793 included ii2 (+33 without it) and
ten RAM32M per lane (−96 with the 10-bit memory). Combined −6,333 (87.8 → 75.9 %). With
the fork's `carry-trim=on` and the core changes since b610d7d it would be lower again.
Reruns: `EXTRA=rtl/hdmi/tools/area/cap_modea_top.v PACK=1 rtl/hdmi/tools/area/cap_area.sh
cap_modea_top`; `REV=b610d7d VARIANTS="new=pynq/opt/bin/nextpnr-himbaechel" rtl/top/area.sh`.

**Board check of the eye map (2026-12-11, user + JTAG status), passed for alignment:**
`hdmi_passthrough_top` rebuilt at 70fe0fa (`build/hdmi/hdmi_passthrough_top_eyemap/`).
- 1080p60 from the NUC: all three lanes and deskew locked. Eyes 7/7/7 taps, at the same
  centres as the known-good bitstream (lane 1 differs by one tap).
- 1,264 frames with 0 framing, parity or packet errors, apart from 1 audio "B" error at
  the rescan.
- A JTAG rescan (BTN0 equivalent) relocks at once, and a cable replug relocks too
  (user).
- Picture and audio present. The user found the picture quality poor during this session.
  The frame CRC matched the known-good bitstream's reading of the same source earlier
  (`f9ddd200`), and the NUC had just recovered from an output fault, so the source is the
  suspect. An A/B against the known-good bitstream was in progress.
- A/B result (user): the eye-map RTL built with the **original** nextpnr (image X,
  `build/hdmi/pt_X_eyemap_orig/`) looks normal. The old RTL built with the **fork**
  (image Y) looks fine too, "maybe slightly worse". **The eye map passes.** The bad
  first impression was the fork-built image and/or the source material. A low-priority
  "maybe investigate" is at the end of PLAN.md's Later TODOs (quality).

An earlier "nothing works" run turned out to be the NUC not driving its output: RX clock
0, no EDID read, and the known-good bitstream failed the same way. The `DEBUG=0` and fractional `msys` builds are not board-tested (draft top is
area-only).
