# tx-A: RX/TX MMCM bandwidth (survey option T4), 2026-12-16

Brief: `docs/prompts/agent-tx-link.md` task A. Branch `worktree-agent-afaaa9225cfe213d0` (from 14a8075).
Wrapped up early: agent B's TX jitter cleaner (master 48ac034, `TX_CLEAN = 1` in `mode_a_top`)
takes the TX clocks off the RX MMCM in mode A. With B in, `MMCM_BW` changes only the RX's tracking.

## What changed

- `MMCM_BW` parameter (`"OPTIMIZED"` default = unchanged behaviour, `"LOW"`, `"HIGH"`), passed
  `mode_a_top` / `hdmi_passthrough_top` → `hdmi_rx_board` → `hdmi_rx_phy` → `xil_mmcm`
  `BANDWIDTH` (new parameter, default `"OPTIMIZED"`; `msys` is untouched), and
  `hdmi_rx_board` → `rx_clock_ctrl` → `mmcm_drp`. `mmcm_drp` picks the matching DRP table.
- `gen_tables.py`: `MMCM_FILT_BW[bw][mult]`, `mmcm_drp_writes(..., bw)`. `mmcm_drp.vh` now has
  one ROM function per bandwidth: `mmcm_drp_rom_optimized` / `_high` / `_low`. The OPTIMIZED and
  HIGH ROMs are entry-for-entry identical to the old `mmcm_drp_rom`. LOW differs only in the
  loop-filter registers 0x4E/0x4F.
- `build.sh`: `PARAMS='MMCM_BW="LOW"'` (yosys `chparam -set`). `rtl/top/area.sh`:
  `MMCM_BW=LOW|HIGH` for `TOP=mode_a_top` (`hierarchy -chparam` rejects strings), recorded in
  `synth.rev`.
- `spike/mmcm_probe_top.v` now covers all four classes, A–D, and has an `MMCM_BW` parameter.
  `check_mmcm_drp.py` takes `CLASS[:BANDWIDTH]`.
- `test_rx_clock_ctrl.py`: after every class change, the DRP register file must hold the
  table's whole configuration for the expected bandwidth: counters, lock and filter.

## Tables and source

Source: the pinned nextpnr's `himbaechel/uarch/xilinx/mmcm_tables.cc` (`filter_lookup_low`,
`_high`, `_optimized`, `lk_table`, all 64 entries; these are the XAPP888 tables) and
`fasm.cc`, which writes `TABLE[9:0] = filter_lookup_<BANDWIDTH>[MULT-1]` and
`LKTABLE = lk_table[MULT-1]`. A comment in `fasm.cc` states that HIGH programs the same filter
as OPTIMIZED and that LKTABLE does not depend on BANDWIDTH. A script that parses
`mmcm_tables.cc` confirms that `filter_lookup_high == filter_lookup_optimized` in all 64
entries. XAPP888 itself was not re-fetched.

| class | MULT | LOCK (all BW) | FILTER OPTIMIZED = HIGH | FILTER LOW |
|---|---|---|---|---|
| A 120–240 MHz | 5 | 0x73be8fa401 | 0b1101011100 | 0b0010011100 |
| B 60–120 MHz | 10 | 0xe73e8fa401 | 0b1111010100 | 0b0010010100 |
| C 30–60 MHz | 20 | 0xffdf4fa401 | 0b1100000100 | 0b0010011000 |
| D 15–30 MHz | 40 | 0xffcfafa401 | 0b0011010000 | 0b0010110000 |

**HIGH is a no-op in this flow.** It programs exactly the MMCM bits OPTIMIZED does. The only
real alternative is LOW. A wider loop than today's would need hand-picked filter values outside
the tables (not done).

## Checks run

- `sim/hdmi/run.py rx_clock_ctrl` passed in three runs: default (OPTIMIZED),
  `BENCH_PARAMS='{"MMCM_BW": "\"LOW\""}'` and the same with HIGH. Icarus needs the string
  quoted.
- Broken variants, both failing as intended:
  - HDL LOW with `EXPECT_MMCM_BW=OPTIMIZED`: `DRP 0x4e` mismatch at class 1.
  - HDL OPTIMIZED with the bench expecting LOW (the unquoted-parameter run): same failure.
- `check_mmcm_drp.py` against the FASMs from the fork's P&R:
  - `mmcm_probe_top` LOW: A, B, C and D match. `mmcm_probe_top` HIGH: A, B, C and D match.
  - `hdmi_passthrough_top` LOW: class A matches.
  - Broken variant: the LOW FASM checked against the OPTIMIZED table fails, as expected
    (TABLE 0010011100 vs 1101011100).
- Both mode A netlists have `b.rxp.mm.mmcm` with BANDWIDTH LOW (or HIGH), and `msys` still
  OPTIMIZED.
- Not checked on silicon: that the ROM synthesised into mode A is the LOW one. That rests on the
  same parameter chain the bench exercises.

## Builds

- Mode A netlists, synthesis only (`area.sh STAGE=synth`, `CORE_DEFS='-DSAD_DSP -DPACC_DSP'`,
  rtl/h264 from 8059525). Both are **without agent B's change** (tree from 14a8075):
  - `build/areafix/cp33a_dsp`: `MMCM_BW=LOW`. `top.json` sha256 f6636266…cc60, synthesis 223 s.
  - `build/areafix/cp33ah_dsp`: `MMCM_BW=HIGH`. `top.json` sha256 878878bb…c775, synthesis 209 s.
    Its MMCM bits equal OPTIMIZED's: not worth a host run.
  - `top.xdc` in both is `constraints/pynq_z1_hdmi.xdc` + `rtl/top/pynq_z1_mode_a.xdc`.
- `hdmi_passthrough_top` LOW, fork nextpnr, seed 1 (`build/txa/pt_low/`, worktree):
  - **Timing failed, so no bitstream.** `clk_px` reached 134.54 MHz against 148.5 MHz.
  - Other clocks: `tclk_g` 514.40 MHz (PASS), `clk_sys` 139.84 MHz (PASS at 125), `rclk`
    169.81 MHz.
  - Critical path: `b.aud.a.dec.rst_q` drives a CE across the die (routing (120,135) →
    (103,51) → (89,111) → (102,64), 6.61 ns routing in 7.43 ns). That is the
    unfloorplanned audio decoder's reset fan-out. `MMCM_BW` touches only the sysclk DRP ROM
    and an MMCM attribute, so this failure is not caused by the change.
  - Area: 11911 LUT, 12195 FF, 8 BUFGCTRL, 2 MMCM.
  - No re-run: wrap-up was requested.
- The probe builds (`build/txa/probe_*`) exist only for the FASM checks. They are not functional
  images.

## Notes for later (RX side)

- LOW filters more of the source's jitter but follows input wander less. It also suppresses the
  MMCM's own VCO noise (e.g. supply noise on a busy die) less. With B's PLL cleaning the TX,
  LOW on the RX MMCM only narrows the RX's jitter tracking.
- In the RX status, `err_sticky`, the lane locks in `HDMI_ST` / the diag counters and the
  `mmcm_relocks` count would show RX margin loss.
- Merge note: `mode_a_top.v` gained a `#(parameter MMCM_BW ...)` header. Master's B change also
  edits `mode_a_top` (TX_CLEAN), so expect a small conflict there and in `hdmi_rx_board.v`'s
  parameter list.
