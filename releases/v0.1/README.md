# v0.1: first mode A bitstream, end to end on the board (2026-12-15)

HDMI 1080p60 passthrough plus H.264 capture (encoded 1080p30, the Phase 7 target) and audio, streamed
over Ethernet to the recording host and recorded by `mirrorctl`. First successful board run 2026-12-15
(user): `tools/boardtest/run.sh`, 60 s, mode A, `bitrate=20M`.

| File | What |
|---|---|
| `mode_a_top.bit` | the bitstream: `rtl/top/bitstream.sh build/results-cp29 E5` |
| `cp29_P5_placed.json.xz` | its placement (xz; `xz -d` gives the 131 MB placed JSON): cp29 P5, plan D93, read from the host's core dump and refined with `-o place-from` |
| `bt29.tgz` | the host board-test package (bitstream, pump, JTAG scripts, mirrorctl, checks): `tools/boardtest/make_bt.sh` |

- **Source:** mode A netlist from master 3244b68 (`build/areafix/cp29_dsp`, `CORE_DEFS='-DSAD_DSP -DPACC_DSP'`,
  HDMI drop-out fixes without the diagnostic counters); nextpnr fork `sa-region-window` 4ed0f189 (pinned);
  routed by cp29 job E5 (router2, congestion growth 0.5 + box budget): 0 overused wires at iteration 34.
- **Routed clocks (MHz):** clk_core 74.88 (target 71.67), clk_px 174.67 (148.5), clk_sys 133.46 (125),
  tclk_g 457.88 (148.5), aclk 83.02: FCLK0 runs at IO PLL / 13 = 76.92 MHz (PLAN §13; the pump sets it).
- **Board:** 192.168.2.254/24 (PLAN §13), pump from 96a331c (FCLK0 / 13, the new address).
- Records: docs/phases/07-results.md "cp29", vendor/nextpnr.md `sa-region-window`, tools/boardtest/README.md.

```
fc2f4f87128a5193643504d6c7faf17239982d8e7a16bf0a23057c93bc23bd47  mode_a_top.bit
63787730f475215e0d6750cfb7e5a3a9ee56fc4f302bda5600addd71c65f925c  cp29_P5_placed.json.xz
147a36ff7ef376651e8830446d3572235b5508eb80c3b864aa18a98094461e27  bt29.tgz
```
