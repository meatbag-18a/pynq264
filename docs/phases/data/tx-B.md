# tx-B: a jitter-cleaning clock stage for HDMI OUT (2026-12-16)

Brief: `docs/prompts/agent-tx-link.md` task B. Branch `worktree-agent-aae4d5b956e0d3911`.

## Design

```
HDMI IN clk (N18, bank 34) ─IBUFDS─┬─ RX MMCM (X1Y1, OPTIMIZED, DRP classes, unchanged) ─ rx5/rx1 BUFGs ─ ISERDES, RX core, repeater
                                   └─ BUFG tclk_g ─ PLLE2_ADV_X1Y2 (bank 35's CMT, BANDWIDTH LOW, DRP classes)
                                                       ├─ CLKOUT0 5×Fin ─ BUFG tx5 ─ OSERDES CLK
                                                       └─ CLKOUT1 1×Fin ─ BUFG tx1 ─ OSERDES CLKDIV, tx_cdc read side
repeater q (rx1) ─ tx_cdc (16-entry LUT-RAM elastic buffer, Gray write pointer) ─ q (tx1) ─ OSERDES D
```

- **Second stage = PLLE2_ADV, not MMCM.** Bank 35's CMT (`X1Y2`) holds the sysclk MMCM (`msys`,
  sysclk H16 is MRCC_35); its PLL is free in every build (mode A uses 0/4 PLLs). Pinned by a
  `(* LOC = "PLLE2_ADV_X1Y2" *)` attribute in `rtl/hdmi/xil/xil_pll.v` (nextpnr
  `preplace_clocking` reads cell LOCs), so it holds for every top without an XDC line.
- **Input = BUFG'd raw TMDS clock** (`hdmi_rx_phy` `tclk_g`, now also the port `tclk_buf`), not
  rx1: the RX MMCM (DRP reprogramming, lock-loss resets) is not in the TX clock's path, so RX
  events no longer stop the TMDS clock to the TV; the TX keeps running and sends blanking until
  the RX side is back (the F2/F3 intent, now for every RX event, not only LOCKED glitches).
- **Classes.** PLL VCO is 800–1600 MHz (MMCM 600–1200), so the PLL needs its own classes:
  P0 160–240 MHz (M 5), P1 80–160 (M 10, 1080p60 = VCO 1485, the bitstream's static config),
  P2 40–80 (M 20), P3 19–40 (M 40); x5 = VCO/(M/5), x1 = VCO/M. `rtl/hdmi/gen_tx_pll.py` →
  `tx_pll_drp.vh`: XAPP888 register writes (no power reg 0x28 on a PLL); lock and LOW loop-filter
  values = the pinned nextpnr's PLL tables (`fasm.cc write_pll`: `plle2_lock_table`,
  `plle2_filter_low`, harvested from Vivado bitstreams). PLL input minimum is 19 MHz: TMDS
  clocks 15–19 MHz (no HDMI mode) get no TX clock.
- **Sequencing** (`rtl/hdmi/tx_clock_ctrl.v`, sysclk): PLL held in reset until the RX supervisor
  reports a stable input (`cls_valid`) and the measured frequency is in a class; DRP reprogram
  if the class differs; release; `tx_ok` on LOCKED. In RUN only a LOCKED loss > 1 ms, or the
  measured class differing from the loaded one in two consecutive 1 ms samples, restarts it
  (1 µs reset pulse). `tx_rst` = `reset_sync(tx1, ~tx_ok)`: asynchronous assert, release after
  16 tx1 clocks, synchronous to CLKDIV as before.
- **Crossing** (`rtl/hdmi/tx_cdc.v`): same frequency, fixed unknown phase. 16-entry LUT RAM
  written every rx1 clock; 4-bit Gray write pointer through two tx1 flops (one bit changes per
  clock: a sample is the old or the new value). Read side: ALIGN sends CTRL00 (the repeater's
  blanking token) and sets the read pointer 7 behind the synchronised write pointer; after 16
  clocks inside the window [3, 11] → RUN, where the read pointer runs free (fixed latency,
  symbol-exact). Leaving the window (write side reset or its clock stopped, a phase step > 4
  clocks) → ALIGN (counted as a slip). Bounds: synchronised pointer lags 1–2 clocks, so true
  distance d+1..2; LO 3 / HI 11 keep the last RUN read (one clock after the window check) at
  d ∈ [2, 12] (written ≥ 1 clock before, never the slot being overwritten). ±4 clocks of wander
  tolerance (27 ns at 148.5 MHz). Added latency ≈ 11 pixel clocks.
- **Hookup**: `hdmi_rx_board` parameter `TX_CLEAN` (default 0 = today's clocking); 1 in
  `hdmi_passthrough_top` (parameter, default 1) and `mode_a_top`. With TX_CLEAN the
  `rx_rst_ctrl` tx_rst is unused (txsplit / txresync do nothing for the TX; lockf still applies
  to the RX), hdmi_diag's tx_rst input gets the new reset, and DEBUG status bits 528–543 hold
  `{tx_locked, tx_ok, tx_slips[5:0], tx_relocks[7:0]}`. `hdmi_tx_phy.v` is unchanged.

## Benches (cocotb, Icarus)

`sim/hdmi/run.py tx_cdc tx_clock_ctrl` (new; both pass):

| Bench | What | Result |
|---|---|---|
| `tx_cdc` | write = counter on wclk, rclk same mean period with start phase 0, 0.13, 0.37, 0.5, 0.71, 0.93, 0.999 UI, ±1.5 ns sinusoidal wander, ±60 ps jitter, 148.5 MHz, 20k clocks each; 240 MHz with ±0.8 ns; RX events: write reset, write clock stopped 1 µs with reset, write clock stopped without reset, 5-clock rclk phase step | 9/9 pass: every RUN output = previous + 1 (symbol-exact, fixed latency), blank token whenever not in RUN, RUN ~18 clocks after reset release, 0 slips under wander, exactly 1 slip + re-centre per event |
| `tx_cdc` broken `{"TARGET": 15, "HI": 15}` | read pointer too far behind | fails (5/9; phase-dependent overwrites) |
| `tx_cdc` broken `{"LO": 1}` | write stop detected one read late | fails (`rx_events`: one stale symbol) |
| `tx_clock_ctrl` | Python PLLE2 (DRP register file with random background, lock only with a valid VCO 800–1600 config and the right lock/filter registers): 148.5, 74.25, 27, 40, 148.35, 25.175, 165, 108, 239, 241.5 MHz; rx_valid low 300 µs; 20 µs LOCKED glitch; long lock loss; class change under a false lock; input removed | pass: class P0–P3 as designed, reprogram only on class change (8 of 10 steps), kept DRP bits untouched, no write to 0x28, RX event and short glitch leave tx_ok up, long loss → 1 reset pulse and re-lock without reprogramming, false-lock class change → restart + reprogram, no input → PLL in reset |
| `tx_clock_ctrl` broken `{"INIT_CLASS": 0}` | controller thinks the bitstream holds P0 | fails |
| `check_tx_pll_drp.py build/hdmi/pt_txB/top.fasm P1` | DRP table vs the bitstream's PLL bits (counters, LKTABLE, TABLE LOW) | matches (P1 only: the other classes are not in any bitstream; same generator) |

Not run: the existing HDMI suites (no file they read changed except `hdmi_rx_phy.v`, a new output
port, and `hdmi_rx_board.v`, which no bench instantiates); `lane_align_eq.sh` (RX path untouched).

## Builds

### Passthrough-only, fork nextpnr, seed 1 (`build/hdmi/pt_txB`, commit 90fd5ab + ccc8109 tools)

Functional/timing sanity check only (main, 2026-12-16: passthrough images showed no dropouts;
the dropouts are mode A only).

- Placement: `PLLE2_ADV` at `CMT_TOP_L_UPPER_T_X178Y148` = **PLLE2_ADV_X1Y2, bank 35's clock
  region** ("Placed 1 cell(s) from LOC constraints"); RX MMCM X1Y1 (bank 34), msys MMCM X1Y2.
  tx5/tx1 on BUFGCTRL_X0Y6/Y7 (global, no regional-buffer rule involved). BUFGCTRL 10/32,
  MMCME2_ADV 2/4, PLLE2_ADV 1/4.
- Routed Fmax: `tx1` 318.27 MHz (148.5), `clk_px` (rx1) 153.59 (148.5), `clk_sys` 141.74 (125),
  `tclk_buf` (= the old `tclk_g` net, renamed by the new port; only the /8 toggle counter)
  492.61. tx5 clocks only OSERDESes (no fabric path).
- Crossing: worst reported rx1 → tx1 path 2.43 ns (rx_rst → tx_cdc `wr_s` asynchronous clear);
  the data path through the LUT RAM is safe by construction (entries read ≥ 1 clock after they
  are written), not by timing. tx1's own worst path 3.14 ns (a reset fan-out to an SR pin).
- Area of the new logic (yosys alone): tx_cdc 29 LUT + 5 RAM32M + 66 FF + 8 CARRY4;
  tx_clock_ctrl 195 LUT + 131 FF + 30 CARRY4; plus 1 PLL, 2 BUFG.
- Bitstream: `build/bit/tx-B-pllclean/hdmi_passthrough_top.bit`, sha256
  `3dfee06e4d8d7e398504511b95d9b354a2c4a2310f42ab1798858a66c2f2261b`.

### Mode A netlist (VM synthesis only; P&R is main's host package)

`flock … env TOP=mode_a_top OUT=build/areafix/cp33b_dsp STAGE=synth CORE_DEFS='-DSAD_DSP -DPACC_DSP'
rtl/top/area.sh` from this branch at ccc8109 (rtl/h264 from ccc8109; it equals cp32's 4ad7a68 in
every synthesised file: the only RTL difference to cp32 is this task's). `top.xdc` = 
`constraints/pynq_z1_hdmi.xdc` + `rtl/top/pynq_z1_mode_a.xdc` (unchanged). `mode_a_top` sets
`TX_CLEAN(1)`.

| synth.stat | cp32_dsp | cp33b_dsp | Δ |
|---|---:|---:|---:|
| LUT1–6 | 33835 | 33998 | +163 |
| FF | 30179 | 30349 | +170 |
| RAM32M | 371 | 376 | +5 |
| CARRY4 | 3223 | 3246 | +23 |
| BUFG | 7 | 9 | +2 |
| PLLE2_ADV | 0 | 1 | +1 |

The netlist's PLLE2_ADV carries `LOC = PLLE2_ADV_X1Y2` (checked in top.json). No new region is
needed: all new cells are under `b.` (`b.txc.tck.*` sysclk controller + PLL + BUFGs,
`b.txc.cdc.*` elastic buffer), inside D93f's capture rectangle. Optional, if plan.py takes a more
specific prefix: `('b.txc.cdc.', (172, 10, 183, 40))` puts the tx1 read side (≈ 70 FF, 5 RAM32M)
next to the HDMI OUT OLOGICs (RIOI3_X73Y121–129 = grid x 185, y 21–30), so the tx1 BUFG tree
spans only that corner and the OSERDESes. Not tried.

## Why this may help mode A (and what it can't fix)

Main's finding: dropouts only in mode A (dense, fork-placed). Before, the TV's TMDS clock was rx5/rx1:
global trees that also clock the whole capture side (thousands of flops across the capture
rectangle), so the OSERDES clocks carried that tree's load-dependent jitter and the
supply noise of a busy die, and every RX MMCM event stopped them. Now the OSERDESes run on
their own PLL (LOW bandwidth, input from the pad clock's BUFG, no fabric load except ~70 flops),
and the data reaches them through a buffer, so (a) source jitter above the PLL's bandwidth is
filtered, (b) the TX clock trees are tiny and local, (c) RX events don't stop the TMDS clock.
It does not change the TMDS_33 drivers, the OSERDES D-input hop timing (task C), or supply noise
on the bank itself.

## What the user should watch (mode A image with TX_CLEAN)

- TV: dropouts (black ~1 s) idle and while recording, over the same time as before.
- Recording: still gap-free; the passthrough latency grows by ~11 pixel clocks (74 ns), nothing
  else changes on the HDMI side.
- Mode A has no JTAG status (DEBUG 0): the new counters (PLL restarts, buffer re-centres) are only
  in DEBUG builds (`hdmi_status.py`, bits 528–543). With the passthrough image: `tx clock:` line —
  PLL locked, TX running, restarts 0, re-centres = number of RX events (each RX reset/relock
  re-centres once; any other count is a finding).
- If the TV shows nothing at all with a mode A image: the PLL is not locking (the DRP path is
  untested on hardware for classes other than P1; 1080p60 = P1 = the bitstream's static
  configuration, no DRP needed).

## Risks / not verified

- No hardware run (passthrough or mode A). Mode A not placed/routed (host only).
- PLL DRP tables for P0, P2, P3 checked only in the bench model and by construction (same generator
  and nextpnr's tables); only P1 is in a bitstream (`check_tx_pll_drp.py` matches).
- PLL LOCKED behaviour with BANDWIDTH LOW on a source that changes frequency slightly
  (148.5 ↔ 148.35) is not measured: if LOCKED drops > 1 ms, the TX restarts (≈ 1 frame black).
- Nextpnr times rx1 and tx1 as separate clocks; the LUT-RAM data crossing is safe by
  construction (bench), not by STA.
- TMDS clocks 15–19 MHz (below the PLL's input range): no TX output (no HDMI mode is there).
- tx_clock_ctrl is larger than needed (195 LUT, a 32-bit timer); trim if area matters.

