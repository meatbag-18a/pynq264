# v0.21: v0.2 re-routed with the router ordered by slack (2026-12-17)

The same design, netlist and placement as [v0.2](../v0.2/README.md); only the route differs: cp41 job S1 re-routed
v0.2's placement (cp40 PB) with the router's queue ordered by worst slack (`--router2-slack-order`, on top of v0.2's
growth 0.25 + box budget + `--tmg-ripup`). It converged faster (41 iterations vs 53) with more margin on the core clock.

| File | What |
|---|---|
| `mode_a_top.bit` | the bitstream: `rtl/top/bitstream.sh build/results-cp41 S1` |
| `bt42.tgz` | the host board-test package (bitstream, pump, JTAG scripts incl. `jtag_sw/hdmi_status.py --diag`, mirrorctl, checks): `tools/boardtest/make_bt.sh bt42` |
| placement | unchanged from v0.2: `../v0.2/cp40_PB_placed.json.xz` |

- **Source:** netlist `build/areafix/cp39_dsp` (rtl/h264 9b265f7, `CORE_DEFS='-DSAD_DSP -DPACC_DSP'`, `DIAG=2`), as v0.2.
  Routed by nextpnr fork `cp40-nextpnr` 82ff38f7 (v0.2's f631bdb2 + the carry-chain eviction fallback, a placer change
  that a reloaded route does not use), chipdb `-dspsdf-bufr`: 0 overused wires at iteration 41.
- **Clocks (MHz), routed vs what the board runs** (v0.2 in brackets): clk_core **78.73** [77.18] (runs 71.43 = 1000 / 14),
  clk_sys **139.88** [139.08] (125), clk_px 173.97 [172.86] (148.5), b.tx1 309.69 [302.11] (148.5), tclk_buf 611.62
  (148.5), aclk 98.46 [96.63] (FCLK0 90.91). Every clock is better than v0.2's. PLL in the FASM: ×8, / 14 (clk_core),
  / 5 (200 MHz).
- **Board:** 192.168.2.254/24, pump 5a291411 (bt38's).
- Records: docs/phases/07-results.md "cp41".

```
a6f9df92d0c9ba4aeb5415e638fe2f93ca37bf7c3fab0f78f54b90828fa3bec0  mode_a_top.bit
2ba1f5a7a7b81c6308d2c6845f3798c96af3fce2780362b3d09ece5d75e8ea8e  bt42.tgz
```
