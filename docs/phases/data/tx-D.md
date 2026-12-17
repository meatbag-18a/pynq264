# tx-D: HDMI OUT on BUFIO / BUFR (2026-12-16)

Brief: `docs/prompts/agent-tx-bufio.md`. Branch `worktree-agent-a4363967c541bcdb3`.
§1–3: feasibility (two answers were no: the PLL cannot reach BUFIO/BUFR, the zynq7 chipdb had no
BUFR bel). Main's decisions (user-approved, 2026-12-16): msys moves to bank 35's PLL (clk_core
71.43 MHz), the TX clean-up stage moves to bank 35's MMCM (LOW) driving a BUFIO + BUFR /5, a new
chipdb with BUFR bels (main/another agent). §4–10: the design, benches, passthrough build, mode A
netlist, the region options and the clk_core list. Test design and script: `tx-D/`.

## 1. Can the bank-35 PLL / MMCM drive a BUFIO and a BUFR there?

**PLL: no. MMCM: yes.** Source: Project X-Ray's database (`prjxray-db/zynq7`), plus a P&R test.

- The CMT-to-I/O "high-performance" clock lines (PERF) start only at the MMCM.
  `tile_type_CMT_TOP_L_LOWER_B.json` (the MMCM tile) has pips `CMT_LR_LOWER_B_MMCM_CLKOUT0..3`
  (and `CLKFBOUT`) → `CMT_L_LOWER_B_CLK_PERF0..3`, with bits in `segbits_cmt_top_l_lower_b.db`.
  `CMT_TOP_L_UPPER_T` (the PLL tile) has no pip to any PERF wire. In `HCLK_CMT_L`, the
  `HCLK_CMT_MUX_PHSR_PERFCLK0..3` sources are only `HCLK_CMT_MUX_MMCM_MUXED0..3` (plus the
  PHASER_IN clocks). In `HCLK_IOI3`, the BUFIO input is `HCLK_IOI_IO_PLL_CLKn` (= PERF), and the BUFR
  input `RCLK_BEFORE_DIVn` comes from `RCLKn` = `IO_PLL_CLKn_DMUX`. So a CMT reaches BUFIO and BUFR
  only through its MMCM's CLKOUT0..3. (As I remember it, UG472 says the same thing: only the MMCM has
  the high-performance clock paths. I didn't open UG472 for this report.)
- Test (`tx-D/tbio_top.v`, one design with four OSERDES pairs on the HDMI OUT pins, x5 on a BUFIO,
  x1 on a BUFG, sysclk in), fork nextpnr with today's chipdb, seed 1:
  - `USE_PLL=1` (`PLLE2_ADV_X1Y2`): **`ERROR: Failed to route arc 0.0 of net 'x5_u', from
    X178Y8/PLLE2_ADV_X0Y0.CLKOUT0 to X185Y26/BUFIO_X0Y0.I`**.
  - `USE_PLL=0` (`MMCME2_ADV_X1Y2`, CLKOUT0 742.5 MHz): routes, `fasm2frames` and `xc7frames2bit`
    pass. The routed FASM shows the PERF path end to end:
    ```
    CMT_TOP_L_LOWER_B_X178Y113.CMT_L_LOWER_B_CLK_PERF0.CMT_LR_LOWER_B_MMCM_CLKOUT0
    HCLK_CMT_L_X178Y130.HCLK_CMT_MUX_PHSR_PERFCLK1.HCLK_CMT_MUX_MMCM_MUXED0
    HCLK_IOI3_X185Y130.HCLK_IOI_IO_PLL_CLK1_DMUX.HCLK_IOI_IOCLK_PLL1
    HCLK_IOI3_X185Y130.BUFIO_Y3.IN_USE          (site BUFIO_X0Y3 = wires IO_PLL_CLK1 / BUFIO_O1)
    RIOI3_X73Y121/125/127/129.IOI_OCLK_0/1, IOI_OCLKM_0/1 . IOI_IOCLK1   (all 8 OSERDESes)
    ```
    x1 (BUFG) Fmax is 506 MHz against a 148.5 MHz target. The bitstream was not run on hardware.
- **Consequence:** bank 35's MMCM (`MMCME2_ADV_X1Y2`) is the only CMT output that can feed HDMI OUT's
  BUFIO and BUFR. Today `msys` uses it (sysclk H16 is MRCC_35, so the placer puts msys in that CMT;
  tx-C §2). Agent B's clean-up stage is the PLL in the same CMT, which can't do this. Mode A
  uses 2 of the 4 MMCMs (RX at X1Y1, msys at X1Y2), so `MMCME2_ADV_X1Y0` and `X0Y0` are free.

## 2. Are the four HDMI OUT OSERDES in one clock region?

**Yes.** `package_pins.csv`: L16/L17 = IOB_X1Y128/127, K17/K18 = X1Y126/125, K19/J19 = X1Y130/129,
J18/H18 = X1Y122/121. All are bank 35, in OLOGIC tiles RIOI3_X73Y121–129 (grid x 185, y 21–30). Their
HCLK_IOI3 is `HCLK_IOI3_X185Y130` (grid y 26), with BUFIO_X1Y8–11 and BUFR_X1Y8–11, in clock region
**X1Y2** (`tilegrid.json`). That is the same region as `MMCME2_ADV_X1Y2` (CMT_TOP_L_LOWER_B_X178Y113)
and `PLLE2_ADV_X1Y2`. The test above used one BUFIO for all four pairs.

## 3. Toolchain support

- **Project X-Ray:** documents both. `segbits_hclk_ioi3.db` has `BUFIO_Y0..3.IN_USE`,
  `BUFR_Y0..3.IN_USE`, `BUFR_Y0..3.BUFR_DIVIDE.{BYPASS,D1..D8}`, the `RCLK_BEFORE_DIV` input muxes
  and the `IO_PLL_CLKn_DMUX` pips.
- **Fork nextpnr (4ed0f189):**
  - Packs BUFIO and BUFR (`pack_clocking.cc` 369–378).
  - Pins pad-fed ones (`constrain_bufios`) and constrains a regional buffer's sinks to its clock
    region (`constrain_regional_clock_sinks`; option `-o macro-region=<prefix>:<buffer>`).
  - Writes the FASM from the cell: `fasm.cc` `write_bufr` emits `BUFR_Yn.IN_USE` +
    `BUFR_DIVIDE.Dn` from `BUFR_DIVIDE`, and `write_bufio` emits `BUFIO_Yn.IN_USE`.
  - **BUFIO works** (test above).
- **BUFR: not in the zynq7 chipdb.** With BUFR_DIVIDE 5 (x1 from the BUFIO's source), the test
  stops at placement: `ERROR: Unable to place cell 'br', no BELs remaining to implement cell type
  'BUFR_BUFR'`. The utilisation table lists BUFIO 16 but no BUFR. Cause: the fork's site metadata
  `himbaechel/uarch/xilinx/meta/zynq7/` has **no `site_type_BUFR.json`**. `meta/artix7/` and
  `meta/virtex7/` have one, and the two are byte-identical (sha256 `26780572…74a2`). The generator
  (`gen/xilinx_device.py get_site_type_data`) then builds the BUFR sites with no bel. The zynq7
  `site_type_BUFIO.json` is identical to artix7's, so the BUFR file is very likely just missing.

### Fork change needed for BUFR (for main; not made)

1. In the fork, add `himbaechel/uarch/xilinx/meta/zynq7/site_type_BUFR.json` as a copy of
   `meta/artix7/site_type_BUFR.json` (no change to the content). The same file goes into the
   installed copy `pynq/opt/share/nextpnr/himbaechel/uarch/xilinx/meta/zynq7/` through the usual
   install.
2. Regenerate `build/chipdb/chipdb-xc7z020clg400-1.bin` and the `-dspcal`/`-dspsdf` variants with
   `rtl/h264/eval/pnr.sh`'s generator. This is a heavy job (pypy).
3. To check it: `docs/phases/data/tx-D/run.sh 0 mmcm` (MMCM → BUFIO + BUFR /5) should place, route and
   assemble, with `HCLK_IOI3_X185Y130.BUFR_Yn.IN_USE` and `BUFR_Yn.BUFR_DIVIDE.D5` in the FASM.
   Not run.

### 3a. With the BUFR chipdb (main, 2026-12-16)

`build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin` (sha256 `437d54ff…`, zynq7 `site_type_BUFR.json`
added on a fork branch; `docs/phases/data/chipdb-bufr.md` on master). The test design with BUFR /5
(`tx-D/run.sh 0 mmcm_bufr`, `DB=` that chipdb) places, routes and assembles; x1 506→560 MHz Fmax;
FASM (one PERF line, IO_PLL_CLK2, feeds both buffers):

```
CMT_TOP_L_LOWER_B_X178Y113.CMT_L_LOWER_B_CLK_PERF3.CMT_LR_LOWER_B_MMCM_CLKOUT0
HCLK_CMT_L_X178Y130.HCLK_CMT_MUX_PHSR_PERFCLK2.HCLK_CMT_MUX_MMCM_MUXED3
HCLK_IOI3_X185Y130.HCLK_IOI_IO_PLL_CLK2_DMUX.HCLK_IOI_IOCLK_PLL2 ; .BUFIO_Y0.IN_USE  (BUFIO_X0Y0 = IO_PLL_CLK2)
HCLK_IOI3_X185Y130.HCLK_IOI_RCLK2.HCLK_IOI_IO_PLL_CLK2_DMUX ; .HCLK_IOI_RCLK_BEFORE_DIV0.HCLK_IOI_RCLK2
HCLK_IOI3_X185Y130.BUFR_Y2.IN_USE ; .BUFR_Y2.BUFR_DIVIDE.D5                   (BUFR_X0Y2 = RCLK_BEFORE_DIV0)
RIOI3_X73Y121/125/127/129.IOI_OLOGIC0/1_CLKDIV.IOI_RCLK_FORIO0 (8 OSERDES CLKDIV on the BUFR)
```

The nextpnr-xilinx shim takes the device from the chipdb file name, so a chipdb under another name
must be linked as `chipdb-xc7z020clg400-1.bin`; `rtl/hdmi/build.sh` now does this itself (`DB=<file>`
or `DB=bufr`).

## 4. Design (TX_BUFIO = 1)

```
tclk_buf (BUFG'd raw TMDS clock) ─ MMCME2_ADV_X1Y2 (TX clean-up, LOC-pinned, BANDWIDTH TX_MMCM_BW = LOW,
                                   MMCM classes A-D over the DRP, static class A: M 5, CLKOUT0 /1)
                                     CLKOUT0 = 5 x Fin ─┬─ BUFIO ─────────────── tx5: OSERDES CLK (8)
                                                        └─ BUFR /5 (CLR = ~tx_ok) tx1: OSERDES CLKDIV, OREG,
                                                                                 tx_cdc read side, reset sync
sysclk (H16, MRCC_35) ─ PLLE2_ADV_X1Y2 (msys, LOC-pinned): VCO 1000 MHz, /5 = 200.0 MHz (IDELAYCTRL),
                                                           /14 = 71.43 MHz clk_core (MSYS_CORE = 1; /8 unused with 0)
```

Files (branch `worktree-agent-a4363967c541bcdb3`, on master 1e02597 + agent A's branch merged, c9e1663):

- `rtl/hdmi/xil/xil_bufio.v`, `xil_bufr.v` (new thin wrappers; BUFR CE tied high), `xil_mmcm.v`
  (`LOC_X1Y2` parameter, like `xil_pll.v`).
- `rtl/hdmi/tx_bufio_clk.v` (new): BUFIO + BUFR /5 + the tx1 reset synchroniser, and the sequencing
  below.
- `rtl/hdmi/tx_clock_ctrl.v`: `PRIM` ("PLL" = tx-B, "MMCM") and `MMCM_BW`. MMCM mode uses the RX
  MMCM's classes and agent A's per-bandwidth DRP ROMs (`mmcm_drp.vh`, power register 0x28 included):
  A 120–240 MHz, B 60–120, C 30–60, D 15–30, none above 240 / below 15. Everything else (sampling,
  two-sample class change, LOSS_US filter, S_PULSE) as tx-B.
- `rtl/hdmi/hdmi_tx_clk.v`: `BUFIO` (default 0 = tx-B's PLL + BUFGs, unchanged apart from the
  generate block name `pll`), `MMCM_BW` (LOW), `MMCM_INIT_CLASS` (0 = A).
- `rtl/hdmi/top/hdmi_rx_board.v`: `TX_BUFIO` (default 0) and `TX_MMCM_BW` ("LOW"); with
  `TX_CLEAN && TX_BUFIO` msys is `xil_pll` (PLLE2_ADV_X1Y2) instead of the MMCM.
  `hdmi_passthrough_top` gets `TX_BUFIO` (default 0) / `TX_MMCM_BW`; **`mode_a_top` sets
  `TX_BUFIO = 1`** (parameter, default 1) and `TX_MMCM_BW = "LOW"`.
- `rtl/hdmi/hdmi_tx_phy.v`: the OREG stage's `oreg_rst` now **asserts asynchronously** (releases on
  clk_x1 as before; one FDPE). Needed because CLR stops tx1 while the BUFIO's CLK may still toggle:
  a reset registered on the stopped tx1 never reached the OSERDES (the bench showed the OSERDES
  repeating its last word on the unclean clock). Same behaviour for every other configuration.
- `rtl/hdmi/build.sh`: `DB=` chipdb option (above). `rtl/top/bitstream.sh`, `pynq_z1_mode_a.xdc`:
  clk_core target 71.43 MHz. `sim/hdmi/check_mmcm_drp.py`: `@<tile>` selector.

### Reset / lock sequencing (BUFR CLR)

- `clr = ~tx_ok` straight from tx_clock_ctrl's `tx_ok` flop into the BUFR's CLR and the tx1 reset
  synchroniser's asynchronous set (no other logic in front of CLR).
- **tx_ok 1 → 0** (lock lost > LOSS_US, class change, input gone): CLR asserts (BUFR output low,
  divider cleared), `tx_rst` and the OSERDES reset assert at once (asynchronously). tx_clock_ctrl
  raises the MMCM reset one sysclk *later* (S_RUN → S_PULSE), so CLR is up before the MMCM output
  can stop or misbehave (bench-checked: `tx_clock_ctrl_mmcm` ordering monitor).
- While the MMCM is in reset, being reprogrammed or not locked, tx_ok stays 0: no tx1 edge reaches
  the fabric or the OSERDESes (an MMCM output before LOCKED is not guaranteed clean).
- **tx_ok 0 → 1** only after the synchronised LOCKED: CLR releases on a locked clock, the divider's
  first rising edge is an x5 rising edge, and `tx_rst` releases after 16 tx1 clocks, synchronously to
  CLKDIV; `oreg_rst` one tx1 later. tx_cdc then re-centres (ALIGN → RUN) as in tx-B.
- A LOCKED glitch shorter than LOSS_US (1 ms) changes nothing (tx_ok, CLR stay), as in tx-B.
- CE is tied high (only CLR is used).

## 5. Benches (cocotb, Icarus; `sim/hdmi/run.py`)

| Bench | What | Result |
|---|---|---|
| `tx_bufio` (new) | x5 source modelling the MMCM output (stopped / random runt pulses before lock / clean, 1350 ps), `tx_bufio_clk` + `tx_cdc` + `hdmi_tx_phy` (OREG, OSERDES models), serial lanes decoded against the clock lane; write side a 30-bit counter; start-up + 6 MMCM restarts with x5 at a random phase each time; checker: every CLKDIV rise on a CLK rise, no runt / wrong-width CLKDIV pulse, tx_rst released on a CLKDIV edge | **pass**: 20 787 words in RUN, every decoded word BLANK or previous + 1 (symbol-exact, fixed latency per run), 0 slips, err align/width/rst 0/0/0 |
| `tx_bufio` broken `{"USE_CLR": 0}` | BUFR CLR tied low | **fails**: 5524 runt/wrong-width CLKDIV pulses (the unlocked MMCM's runts reach tx1) |
| `tx_bufio` broken `{"DIV": "\"4\""}` | BUFR / 4 | **fails**: no data after start-up (CLK:CLKDIV not 5:1) |
| `tx_clock_ctrl_mmcm` (new; `tx_clock_ctrl` PRIM MMCM, LOW) | Python MMCME2: DRP register file, locks only with the full LOW table config (counters, LKTABLE, filter) for VCO 600–1200; 148.5, 74.25, 27, 40, 148.35, 25.175, 165, 108, 239, 15.5, 59.4 MHz; 241.5 (no class); RX event; 20 µs LOCKED glitch; long loss; input removed; ordering monitor (tx_ok low one sysclk before the MMCM reset rises, never high in reset) | **pass**: classes A–D as designed, 10 reprograms (class changes only), kept bits untouched, 241.5 MHz held in reset, ordering 0 violations |
| `tx_clock_ctrl_mmcm` broken `EXPECT_MMCM_BW=LOW BENCH_PARAMS='{"MMCM_BW": "\"OPTIMIZED\""}'` | OPTIMIZED filter into a LOW MMCM | **fails** (tx_ok never 1 after the first reprogram) |
| `oserdes repeater tx_cdc tx_clock_ctrl rx_chain island_e2e audio_e2e` | regression (OSERDES model change: RST also clears the shifter; OREG reset change; tx_clock_ctrl PRIM default PLL) | **all pass** (repeater: latency 102 bits, as tx-C) |
| `check_mmcm_drp.py build/hdmi/pt_txD/top.fasm A:LOW@X178Y113 … A@X178Y61` | TX MMCM's bitstream config vs the LOW table; RX MMCM vs OPTIMIZED | both **match** |

Not run: `lane_align_eq.sh` (RX path untouched), the other HDMI benches (files unchanged).

## 6. Passthrough-only build (VM, fork nextpnr, BUFR chipdb, seed 1)

`DB=bufr OUT=build/hdmi/pt_txD PARAMS='TX_BUFIO=1' NEXTPNR_ARGS='-o region=b.:none -o
region=b.txp.oreg_:176,16,176,35 -o region=b.txc.cdc.:162,10,176,45 -o
region=b.txc.tck.mm.bck.:162,10,176,45' rtl/hdmi/build.sh hdmi_passthrough_top` at bc6614b.

- Regions: `b.txp.oreg_` 31/31 inside; `b.txc.cdc.` 171/171 inside (62 FF, 100 LUT, 9 CARRY4);
  `b.txc.tck.mm.bck.` 15 FF inside, 2 outside = the BUFIO and BUFR cells themselves (not CLB).
  The routed result proves every tx1 sink is in clock region X1Y2 (a BUFR cannot route elsewhere).
- Clocking sites (FASM): TX MMCM `CMT_TOP_L_LOWER_B_X178Y113` (MMCME2_ADV_X1Y2), RX MMCM X178Y61
  (X1Y1), msys PLL `CMT_TOP_L_UPPER_T_X178Y148` (PLLE2_ADV_X1Y2, M 8, /5, /8). BUFG 8/32 (tx-B: 10),
  MMCM 2/4, PLL 1/4, BUFIO 1/16, BUFR 1/16.
- **FASM, BUFIO/BUFR:**
  ```
  CMT_TOP_L_LOWER_B_X178Y113.CMT_L_LOWER_B_CLK_PERF0.CMT_LR_LOWER_B_MMCM_CLKOUT0   (-> BUFIO)
  CMT_TOP_L_LOWER_B_X178Y113.CMT_L_LOWER_B_CLK_PERF2.CMT_LR_LOWER_B_MMCM_CLKOUT0   (-> BUFR)
  HCLK_CMT_L_X178Y130.HCLK_CMT_MUX_PHSR_PERFCLK0.HCLK_CMT_MUX_MMCM_MUXED0
  HCLK_CMT_L_X178Y130.HCLK_CMT_MUX_PHSR_PERFCLK3.HCLK_CMT_MUX_MMCM_MUXED2
  HCLK_IOI3_X185Y130.HCLK_IOI_IO_PLL_CLK0_DMUX.HCLK_IOI_IOCLK_PLL0 ; BUFIO_Y2.IN_USE   (BUFIO_X0Y2 = IO_PLL_CLK0)
  HCLK_IOI3_X185Y130.HCLK_IOI_RCLK3.HCLK_IOI_IO_PLL_CLK3_DMUX ; HCLK_IOI_RCLK_BEFORE_DIV3.HCLK_IOI_RCLK3
  HCLK_IOI3_X185Y130.BUFR_Y1.IN_USE ; BUFR_Y1.BUFR_DIVIDE.D5                         (BUFR_X0Y1 = RCLK_BEFORE_DIV3)
  RIOI3_X73Y121..129.IOI_OCLK_0/1, IOI_OCLKM_0/1 . IOI_IOCLK0   ; 8 x IOI_OLOGICn_CLKDIV.IOI_RCLK_FORIO*
  ```
  Here the router took two PERF lines from the same CLKOUT0 (BUFIO via line 0, BUFR via line 3);
  in the small test both used one line. The prjxray pip delays of the four lines are identical
  (MUXED→PERFCLK 0.874 ns slow max, DMUX pips equal), so the model sees no skew; the silicon's
  BUFIO/BUFR alignment is Xilinx's characterised path either way.
- **Routed Fmax:** `b.tx1` (BUFR) **333.00 MHz** (148.61 target), `b.aud.a.clk_px` **158.60**
  (148.5; 144.74 after placement, closed in routing), `b.aud.a.clk_sys` **146.20** (125),
  `b.rxp.tclk_buf` 566.57, JTAG/aux clocks pass. Router converged at iteration 8 (0 overused).
  tx1's worst path: tx_cdc's write-pointer synchroniser → pointer compare, all in CLB (162, 15–16).
  tx5 (BUFIO) clocks only OSERDESes (no fabric path; the OSERDES is untimed, tx-C).
- `check_mmcm_drp.py`: TX MMCM = class A LOW table, RX MMCM = class A OPTIMIZED: both match.
- Area (nextpnr): SLICE_LUTX 12310, SLICE_FFX 12413 (tx-B + OREG build: 12312 / 12412).
- Bitstream `build/bit/tx-D-bufio/hdmi_passthrough_top.bit`, sha256
  `be7e47e2f6a688b2d5b1cec6a93990e5884cd7421b108eb68bec9a49038a75ee` (README there).

## 7. Mode A netlist (VM synthesis; P&R is main's host package)

`heavy.sh … env TOP=mode_a_top OUT=/home/user/projects/fpga-video-mirror/build/areafix/cp35_dsp STAGE=synth
REV=4ad7a68 DIAG=2 CORE_DEFS='-DSAD_DSP -DPACC_DSP' TMPDIR=$PWD/build/tmp rtl/top/area.sh` from c8bd402
(wall 231 s); `top.xdc` = `constraints/pynq_z1_hdmi.xdc` + `rtl/top/pynq_z1_mode_a.xdc`.
top.json sha256 `b749dc81…df8a`, top.xdc `ce5181d2…f316`. `mode_a_top` defaults `TX_BUFIO = 1`,
`TX_MMCM_BW = "LOW"` (RX `MMCM_BW` default OPTIMIZED, synth.rev `MMCM_BW=default`).

| synth.stat | cp34_dsp | cp35_dsp | Δ |
|---|---:|---:|---:|
| LUT1–6 | 34015 | 34077 | +62 |
| FDRE/FDSE/FDCE/FDPE | 30210/385/16/52 | 30210/385/16/53 | +1 FDPE (oreg_rst) |
| MUXF7 / MUXF8 | 45 / 4 | 48 / 6 | +3 / +2 |
| BUFG | 10 | 8 | −2 (tx5/tx1) |
| BUFIO / BUFR | 0 / 0 | 1 / 1 | +1 / +1 |
| MMCME2_ADV / PLLE2_ADV | 2 / 1 | 2 / 1 | (roles swapped) |

Checked in top.json: `LOC = MMCME2_ADV_X1Y2` (TX MMCM, BANDWIDTH LOW), `LOC = PLLE2_ADV_X1Y2`
(msys, CLKOUT1_DIVIDE 14), `BUFR_DIVIDE = "5"`. The 64 "multiple conflicting drivers" warnings
(aud.dec.ecc) are in cp34's synth.log too.

## 8. For main's next package (plan D93h + these)

- **Chipdb:** the BUFR one, `chipdb-xc7z020clg400-1-dspsdf-bufr.bin`, for every P&R of this netlist
  (the host package's CHIPDB; the old chipdb has no BUFR bel and fails at placement).
- **Region options** to add to D93h (all inside the capture rectangle, clock region X1Y2 = CLB rows
  y 1–51, CLB columns 162/163/169/172/173/176 nearest the HDMI OUT IOIs at x 185, y 21–30):
  ```
  ('b.txc.cdc.',        (162, 10, 176, 45))     # tx_cdc (both sides; read side on the BUFR)
  ('b.txc.tck.mm.bck.', (162, 10, 176, 45))     # the 16-flop tx1 reset synchroniser
  ('b.txp.oreg_',       (176, 16, 176, 35))     # C's OREG stage: stays as it is
  ```
  i.e. `-o region=b.txc.cdc.:162,10,176,45 -o region=b.txc.tck.mm.bck.:162,10,176,45` next to C's
  `-o region=b.txp.oreg_:176,16,176,35`. Expected log lines: "b.txc.cdc.: … N of N labelled cells
  constrained" (171 in the passthrough), "b.txc.tck.mm.bck.: 15 of 17" (the 2 free ones are the
  BUFIO/BUFR cells). The fork also confines a BUFR's clock sinks to its clock region on its own
  (`constrain_regional_clock_sinks`), but the explicit rectangles keep them next to the IOIs.
  Not tried in mode A (no mode A P&R on the VM).
- **Package checks:** `make_cp34.sh`-style greps: add `MMCME2_ADV_X1Y2` and `BUFR_DIVIDE` in top.json
  (the `PLLE2_ADV_X1Y2` grep still matches: it is msys now). `bitstream.sh`'s clk_core target is
  71.43 MHz (changed here); a `b.tx1` ≥ 148.5 check would be worth adding (the BUFR clock's name in the
  passthrough log; not added, the mode A name is unverified). `bitstream.sh` checks `b.rxp.tclk_g`,
  which tx-B renamed `b.rxp.tclk_buf` (seen in this log): check that line before the next package.
- `.place` dumps from the old chipdb need a re-dump (main's note); placed JSONs are fine.

## 9. clk_core = 71.67 MHz dependencies (msys on the PLL: 71.43 MHz, −0.33 %)

Searched rtl/, sw/, sim/, constraints/ for 71.67 / 71666 / 13.95 / CORE_HZ / cycle budgets:
- Changed (RTL side): `rtl/top/bitstream.sh` (target 71.67 → 71.43, warning text),
  `rtl/top/pynq_z1_mode_a.xdc` and `hdmi_rx_board.v` / `mode_a_top.v` comments.
- sw/pump: **nothing depends on it.** The only core-clock-cycle quantity is the encoder watchdog
  `wd_limit` = 150000 core cycles (`tsnet.c:184`; 2.09 → 2.10 ms) and `max_mb_cycles` (a read-back
  statistic). The grep found no other core-clock frequency or cycle constant in sw/pump.
- Documentation still saying 71.67: `PLAN.md` (§ ~340, ~770: "71.67 stays the aim", bitstream.sh
  range 63.31–71.67), `docs/encoder-interface.md` 36, 242; `sim/enc/test_pl.py` / `test_enc_*`
  docstrings (13.954 ns bench clock: harmless); `rtl/h264/eval/handoff/make_cp*.sh` "Clock targets:
  clk_core 71.67" text and `place_ab.sh --freq 71.67` (eval scripts). Left for main (plan text).
- Throughput: 71.43 / 63.31 = +12.8 % over 1080p60's minimum (was +13.2 %).

## 10. Risks / not verified

- **No hardware run** (passthrough or mode A); mode A not placed/routed (host only).
- BUFIO at 742.5 MHz is still over DS187's -1 FMAX_BUFIO (600 MHz), and the BUFR's input runs at the
  same 742.5 MHz (DS187's note, from memory: the BUFR's maximum *input* frequency is the BUFIO's).
  Both on dedicated short paths, but out of spec, as the brief says.
- The BUFIO input-select / PERF pips are as nextpnr emits them; no Vivado reference bitstream. In the
  passthrough the BUFIO and BUFR are fed from two PERF lines of the same CLKOUT0 (equal in the
  prjxray model); in the test design from one.
- The TX MMCM's DRP classes other than A are checked only in the bench model and by construction
  (agent A's tables, checked against `mmcm_probe_top` FASMs for A–D with LOW in tx-A.md); A LOW is in this bitstream (matches).
- OSERDES CLK/CLKDIV alignment and the D/RST hop are still untimed (tx-C); the BUFR's divide phase
  relation is modelled, not measured.
- During an MMCM restart the last symbol is cut by the asynchronous OSERDES reset (the link stops
  there anyway: the TMDS clock lane stops with it).
- msys now runs on the PLL with BANDWIDTH OPTIMIZED (nextpnr's PLL filter table), sysclk via the
  local CCIO path; IDELAYCTRL still gets exactly 200.0 MHz. clk_core 71.43 MHz is 0.33 % slower.
- `hdmi_tx_phy`'s oreg_rst change also applies to non-BUFIO builds (async assert, sync release).
