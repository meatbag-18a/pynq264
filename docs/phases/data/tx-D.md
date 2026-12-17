# tx-D: HDMI OUT on BUFIO / BUFR (2026-12-16) — feasibility only

Brief: `docs/prompts/agent-tx-bufio.md`. Branch `worktree-agent-a4363967c541bcdb3`.
Status: **stopped after the feasibility step** (the brief: report before building if any answer
is no). Two answers are no; nothing in `rtl/` was changed. Test design and script: `tx-D/`.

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

## 4. What the design would be (not built)

```
tclk_buf (BUFG) ─ MMCME2_ADV_X1Y2 (TX clean-up, LOW or OPTIMIZED, DRP classes)
                     CLKOUT0 = 5×Fin ─┬─ BUFIO ─ OSERDES CLK (all 8)
                                      └─ BUFR (BUFR_DIVIDE 5, CLR from tx_clock_ctrl) ─ OSERDES CLKDIV,
                                         oreg_*, tx_cdc read side, TX reset_sync   (region X1Y2 only)
sysclk (H16) ─ msys MMCM moved to MMCME2_ADV_X1Y0 (LOC), outputs unchanged (200 MHz, clk_core 71.67)
```

What it needs, beyond `TX_BUFIO`:

- **msys moves off X1Y2**: add a LOC to msys, `MMCME2_ADV_X1Y0`. Sysclk then reaches it through a
  BUFG or the CMT backbone (whether the fork routes the backbone is untested). msys can't move onto
  the PLL without changing clk_core: fractional 5.375 is MMCM-only, and the nearest PLL setting is VCO
  1150 → 191.7 MHz IDELAYCTRL ref / 71.875 MHz clk_core.
- **The TX stage becomes an MMCM**: VCO 600–1200 MHz, so classes like the RX MMCM's
  (`gen_tables.py`), not agent B's PLL classes. `tx_clock_ctrl` gets the MMCM DRP table (power
  register 0x28 included). LOW bandwidth needs MMCM LOW filter/lock values. That is task A's
  `MMCM_BW` work, which is not on master. OPTIMIZED works with the existing tables.
- **BUFR sequencing**: CLR held while the MMCM is not locked or is being reprogrammed. Release it
  after LOCKED (sysclk), so the /5 divider starts on a clean clock. Then release `tx_rst`
  (reset_sync on the BUFR clock, as today) so the OSERDES reset ends after CLKDIV runs.
- **Region**: BUFR sinks must be in clock region X1Y2. That means CLB rows of that region next to
  bank 35, so for mode A a rectangle around x 172–176, y 0–49 for the tx1 cells (`b.txc.cdc.`,
  `b.txp.oreg_`, the reset sync). Alternatively the fork's `-o macro-region=b.txc.cdc.:<BUFR cell>`.
  The exact option is not derived yet: the grid rows of region X1Y2 still need checking against
  D93h.

### Fallback that works with today's chipdb (no fork change)

x5 on BUFIO and x1 on a BUFG from the same MMCM's CLKOUT1 (/5) is exactly the routed test design
above. It takes the 742.5 MHz clock off the global tree (BUFG at 148.5 MHz is within spec). However,
UG471 (from memory) documents BUFIO+BUFR or BUFG+BUFG pairs for OSERDES CLK/CLKDIV, not BUFIO+BUFG,
so the CLK/CLKDIV phase relation would be unspecified. It still needs the MMCM at X1Y2, which means
moving msys.

## Not done / not verified

- No RTL change, no benches, no passthrough image, no mode A netlist: those wait for main's decision
  (fork BUFR metadata + chipdb regeneration; msys move; MMCM-based TX stage).
- The test bitstream `build/tbio/mmcm_bufio/tbio.bit` (sha256 `16995890…15f3`) was not run on
  hardware. The BUFIO input-select bits are as nextpnr emits them; there is no Vivado reference
  bitstream to compare against.
