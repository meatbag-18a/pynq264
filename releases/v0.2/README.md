# v0.2: HDMI OUT on BUFIO/BUFR, faster core, routed with margin (2026-12-17)

Mode A (HDMI 1080p60 passthrough + H.264 capture + audio over Ethernet), the second release. Everything since v0.1:
the TV drop-out work (HDMI OUT clocked from bank 35's MMCM through BUFIO + BUFR / 5 instead of an over-rated BUFG, the
TX clean-up PLL and elastic buffer, an output register stage, the light drop-out counters on JTAG), the input range
override (colour fix), the CAVLC speed-up (option A) and the s2_ipred → s2_xform ready path registered.

| File | What |
|---|---|
| `mode_a_top.bit` | the bitstream: `rtl/top/bitstream.sh build/results-cp40 EB` |
| `cp40_PB_placed.json.xz` | its placement (xz; `xz -d` gives the 136 MB placed JSON): cp40 PB, plan D93j, HeAP random seed 10096123950424812514 |
| `bt41.tgz` | the host board-test package (bitstream, pump, JTAG scripts incl. `jtag_sw/hdmi_status.py --diag`, mirrorctl, checks): `tools/boardtest/make_bt.sh bt41` |

- **Source:** netlist `build/areafix/cp39_dsp`: master with rtl/h264 at **9b265f7** (`CORE_DEFS='-DSAD_DSP -DPACC_DSP'`,
  `DIAG=2`); the rest of the RTL as at c3e81c7 (HDMI fixes 547ddd4, 0314962, b2eafb6, 48ac034, d3389ba, 963d8f6,
  84f494b). nextpnr fork branch `cp40-nextpnr` f631bdb2 (cp35-nextpnr 71f9a5cf: BUFR sites, SERDES/PS7 timing, measured
  clock tree; + a legaliser fallback), chipdb `-dspsdf-bufr`. Placed by cp40 PB, routed by cp40 EB (router2, growth
  0.25 + box budget + `--tmg-ripup`): 0 overused wires at iteration 53.
- **Clocks (MHz), routed vs what the board runs:** clk_core **77.18** (runs 71.43 = 1000 / 14), clk_sys **139.08**
  (125, the board oscillator), clk_px 172.86 (148.5), b.tx1 302.11 (148.5), tclk_buf 611.62 (148.5), aclk 96.63
  (FCLK0 90.91). The tools aimed at clk_core 76.92 and clk_sys 133.33 for margin; the PLL in the bitstream is ×8, / 14
  (clk_core) and / 5 (200 MHz), checked in the FASM.
- **Board:** 192.168.2.254/24, pump 5a291411 (bt38's).
- Records: docs/phases/07-results.md "cp40", vendor/nextpnr.md `cp40-nextpnr`.

```
bc18aa3d1aa97612807520991215039e69fc986e38fb0a47f398f9ffce008a65  mode_a_top.bit
b78c9e0b0c7eeb4bde1006a71bfb5fd5d2a186765a295007e8a87aa7bb543032  cp40_PB_placed.json.xz
c85027e4aff94761affd4fa3100666bc76ac66e8da0f8e882cd9acc55f50d2ba  bt41.tgz
```
