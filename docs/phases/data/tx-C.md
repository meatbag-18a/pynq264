# tx-C: the last hop before the output serialisers (2026-12-16)

Brief: `docs/prompts/agent-tx-link.md`, task C. Branch `worktree-agent-a9fb8c74ea280db63`.
Tools and raw traces: `docs/phases/data/tx-C/`.

## 1. Does nextpnr time repeater → OSERDESE2 at all? No.

- The chipdb has **no OSERDESE2 (nor ISERDESE2, OLOGIC/ILOGIC) timing cell variant**. `xilinx_gen.py`
  (fork, lines ~990–1110) adds variants only for SLICE_LUTX/FFX, SELMUX2_1, CARRY4, the LUT-RAM/SRL
  variants, BRAM (`import_bram_timings`) and the DSP48E1 (table or SDF fragments).
- himbaechel `arch.cc:347` gives a cell `timing_index = get_cell_timing_idx(type)`; with no variant it
  stays −1 and `get_port_timing_class_default` (`arch.cc:568–571`) returns **TMG_IGNORE for every port**.
  The xilinx override (`dsp_timing.cc:329`) only handles DSPs. So D1–D8, RST, CLK and CLKDIV of every
  OSERDESE2 are no timing endpoints: the repeater → D path, the tx_rst → RST path and the CLK/CLKDIV
  relationship are all untimed, in the fork and in the original openXC7 nextpnr alike. (The same holds
  for the ISERDESE2 Q outputs on the receive side: no startpoints.)
- X-Ray's SDF (`prjxray-db/zynq7/timings/RIOI3.sdf`, `LIOI3.sdf`) has no OSERDESE2 cell either, only
  `OLOGICE3_OUTFF*`/`TFF*` (e.g. `OLOGICE3_OUTFF_FF`: D1 setup 0.689::0.834 ns, hold −0.164::−0.143 ns
  vs CK). It is the same gap as the DSP48E1 before cp24.
- `tclk_g` in the logs is the BUFG of the raw TMDS input clock (`hdmi_rx_phy.v`, `bt`: only the
  `tclk_tog` frequency divider runs on it). The TX byte clock is rx1 = `clk_x1`, which nextpnr reports
  as **`b.aud.a.clk_px`**; rx5 (742.9 MHz) gets a derived constraint but has no timed paths.

## 2. The hop, measured

nextpnr's log has nothing on an untimed net, and cp31 E7's `routed.json` was not kept. So the hop was
measured from the routed **FASM**: `tx-C/fasmtrace.py` walks the enabled pips back from each OLOGIC
input wire to the driving CLB output (prjxray `tileconn.json` for nodes, `tile_type_*.json` pip delays,
slow-corner max). Checked against nextpnr's own SDF interconnect delays on the passthrough baseline below
(`--sdf`): the pip sums are 0.07–0.11 ns lower on 36 of 38 pins (wire RC not modelled; 2 pins
0.25/0.56 ns lower), so add ~0.1 ns to the FASM figures.

Placement of the 30 repeater flops vs the OLOGIC sites (X185 Y21/23/25/30; grid Manhattan distance,
`tx-C/hop.py` on `build/results-cp31/out/P7/placed.json`, E7 = P7's placement routed):

| Image | flops at | data hop distance | data hop delay (ns) | tx_rst → RST (ns) | CLK / CLKDIV route |
|---|---|---|---|---|---|
| cp31 E7 (mode A, fork) | x 162–176, y 17–79 | 23–65 tiles (median 56) | 0.69–1.76 FASM ⇒ ~0.8–1.9 | 2.24–2.87 FASM (110 tiles, x149 y99) | BUFG 5/6 → HROW → HCLK_IOI, 0.939 / 0.939 |
| user's known-good passthrough `build/hdmi/hdmi_passthrough_top` (890a1d7, original nextpnr) | — | — | 0.45–1.29 FASM | 1.72–2.66 FASM | BUFG 6/7, 0.939 / 0.939 |
| passthrough rebuild at 14a8075, original nextpnr (`pt_base_orig`, seed 1) | — | — | **0.95–2.29 SDF** (0.87–2.18 FASM) | 2.06–2.61 SDF | BUFG 22/23; CLKDIV 0.999 SDF |

- **E7's hop is no longer than in a known-good original-nextpnr passthrough image** (the 14a8075 rebuild with
  the original nextpnr, the same class of image the user ran without dropouts, has longer hops than E7). Setup budget at
  148.5 MHz: 6.734 ns − clk→Q (~0.45) − 1.9 − OSERDES D setup (not in any database; the OLOGIC OUTFF D
  setup is 0.83) ≈ 3.5 ns of slack. Hold: ≥ 0.7 ns of route against a negative hold. Not a margin problem.
- **The TX clocks are the same in both**: CLK and CLKDIV each come from their own BUFGCTRL of the RX
  MMCM through the same kind of path (GCLK → REBUF → HROW_TOP → BUFHCLK → HCLK_IOI3 → IOI leaf), with
  equal pip sums (0.939 ns each), so the CLK/CLKDIV skew is the silicon's, not the router's.
- **The HDMI OUT IO tiles are configured identically**: the RIOI3/RIOB33 features of the TX tiles
  (excluding routing pips), E7 vs the 890a1d7 passthrough: 210 lines each, no difference. The HCLK_IOI3
  tile differs only in which BUFHCLK index carries the clocks.
- Clocking sites: RX MMCM at MMCME2_ADV_X1Y1 in both; the msys MMCM at X1Y2 (HDMI OUT's clock region)
  in both (mode A: `b.mcore.msys`, clk_core etc.; passthrough: `b.nomcore.msys`).

**Conclusion: on this evidence the fork's placement/routing of the repeater → OSERDES hop and of the
x5/x1 clocks in mode A is not what separates mode A from the dropout-free passthrough images.** What
mode A has and the passthrough has not is the rest of the die (dense core switching, DDR traffic, the
msys MMCM running clk_core in HDMI OUT's clock region) — supply/ground noise on the TX's MMCM, BUFGs or
bank 35 is a candidate this analysis cannot see. Discriminating test (cheap): a **fork-built**
passthrough image on the TV (`build/bit/tx-C-oreg/` below is one). No dropouts there ⇒ the fork is not
the cause, the dense design is.

## 3. The change anyway (hygiene: make the hop short and fixed by construction)

`rtl/hdmi/hdmi_tx_phy.v`: parameter `OREG` (default 1) adds one clk_x1 register stage in front of the
serialisers, 30 data bits + rst, in generate block `oreg` (cells reachable by the prefix
`b.txp.oreg`). One clk_x1 of fixed latency; the capture tap is unchanged. The hop repeater → oreg is
now fabric to fabric and **timed** (clk_px); oreg → OSERDES stays untimed but is a few tiles long when
the flops sit in CLB column x 176 next to the OLOGIC sites:

    -o region=b.txp.oreg_:176,16,176,35

(x 176 is the CLB column next to the HDMI OUT IOI tiles, prjxray SLICE_X112/X113; x 177–184 hold no
slices.) Naming: the regs are `(* keep *) oreg_q0..2, oreg_rst` at module level. Without `keep`
yosys names the nets after the OSERDES wrapper's port (`b.txp.l0.d`) and the prefix matched 0 cells
(first try, aborted). The prefix must not be `b.txp.`: soft-region matching also uses net aliases,
and the repeater's flops drive `b.txp.q0..2`, rx_rst_ctrl's tx_rst flop `b.txp.rst`. In a build
without other regions (passthrough) add `-o region=b.:none`, or neighbour voting pulls the 16-flop
tx reset synchroniser into the rectangle too (seen: 17 cells, aborted); in mode A `b.` labels them.

### Passthrough-only, fork nextpnr, seed 1: TX on the RX MMCM (pre-tx-B), with OREG + region

`build/hdmi/pt_oreg_fork` (fee356d), `-o region=b.:none -o region=b.txp.oreg_:176,16,176,35`.
Log: "31 of 31 labelled cells constrained", after placement "31 cells inside, 0 outside".

| | baseline (14a8075, original nextpnr) | OREG + region (fork) |
|---|---:|---:|
| last hop into D1–D8 (SDF) | 0.95–2.29 ns, untimed | **0.58–1.01 ns incl. RST**, untimed |
| last hop into RST (SDF) | 2.06–2.61 ns, untimed | (in the line above) |
| repeater → oreg (SDF, now timed at clk_px) | — | 1.32–2.77 ns |
| clk_px (rx1, TX byte clock) | 162.23 MHz | 151.81 MHz (worst path: `b.aud.a.dec.rst_q` fan-out, not the TX) |
| clk_sys | 132.75 | 145.29 |
| tclk_g (raw input clock BUFG) | 492.37 | 526.59 |
| SLICE_LUTX / FFX | 14486 / 12195 | 11904 / 12226 (+31 FF from OREG; the LUT cells are not comparable across the two nextpnrs' packers) |
| BUFG / MMCM | 8 / 2 | 8 / 2 |

Bitstream: `build/bit/tx-C-oreg-rxclk/hdmi_passthrough_top.bit`, sha256
`0ac42b3feb8ae09346a6cc5427cf9ecb69d9d375e845be53f58c47f07f024aee`. It is also a **fork-built
passthrough image**: if it shows no dropouts, the fork as such is not the cause.

### Passthrough-only, fork nextpnr, seed 1: tx-B structure (TX_CLEAN = 1) with OREG + region

`build/hdmi/pt_txB_oreg` (6210a9a = this branch with master 48ac034 merged), same options. 31 of 31
constrained, 31 inside after placement. With tx-B the last hop is tx_cdc's read register `q` (tx1) →
OSERDES D; with OREG it becomes tx_cdc q → oreg (timed at tx1) → OSERDES.

| | tx-B alone (`build/hdmi/pt_txB`, agent B's build) | tx-B + OREG + region |
|---|---:|---:|
| last hop into D1–D8 | 0.93–2.00 ns FASM (+~0.1 ⇒ ~1.0–2.1), untimed; tx_cdc q at prjxray CLB x 54–58, ~16 columns from the IOI | **0.48–0.99 ns SDF incl. RST**, untimed |
| last hop into RST | 2.01–2.52 ns FASM, untimed | (in the line above) |
| tx_cdc q → oreg (SDF, timed at tx1) | — | 0.36–1.44 ns |
| tx1 | 318.27 MHz (B's report) | 272.41 MHz (worst path inside tx_cdc: `wg2` → pointer logic, not OREG) |
| clk_px / clk_sys / tclk_buf | 153.59 / 141.74 / 492.61 | 166.83 / 142.31 / 370.37 |
| SLICE_LUTX / FFX, BUFG, MMCM, PLL | — | 12312 / 12412, 10, 2, 1 |

Bitstream: `build/bit/tx-C-oreg-txB/hdmi_passthrough_top.bit`, sha256
`f8090b0beb8a9b8786cfe5ad40e6b1aa38d81eed36a5054e7918c0927b3b02f1`.

tx_cdc's read side needs no region for this hop: with OREG its q → oreg path is timed (tx1, 6.7 ns
budget). B's optional `('b.txc.cdc.', (172, 10, 183, 40))` would only shorten the tx1 clock tree; it
overlaps the OREG column (x 176): harmless for 31 flops, but not tried together.

## 4. Mode A: what main adds

- RTL: merge this branch (`hdmi_tx_phy` OREG = 1 by default; no parameter needed at the top).
- Floorplan D93f: add `('b.txp.oreg_', (176, 16, 176, 35))`, i.e. `-o region=b.txp.oreg_:176,16,176,35`
  (more specific than `b.`, so it wins; 31 SLICE_FFX, no LUTs). Check the log line "Soft region
  'b.txp.oreg_': ... 31 of 31 labelled cells constrained" and "31 cells inside" after placement.
- Latency: one more tx1 (clk_x1) cycle, 10 serial bits, from repeater to pins. The capture tap is
  unchanged. The repeater bench measures 102 bits with OREG (the pre-OREG figure was not re-run).
- Not done: a mode A synthesis (main resynthesises cp33).

## 5. Fork change (for main; not made): OSERDESE2 timing arcs

In `xilinx_gen.py`, next to the BRAM/DSP variants: a cell variant named `OSERDESE2_OSERDESE2`
(arch.cc:347 then picks it up by cell type), with `add_setup_hold("CLKDIV", p, RISING, setup, hold)`
for p in D1–D8, T1–T4, TCE, OCE, RST, and CLK given clock-pin status (FLAG_CLK; no arcs). X-Ray has no
OSERDESE2 figures: take DS187's OSERDES table for -1 (T_OSDCK_D / T_OSCKD_D etc.) or, as a stand-in,
`OLOGICE3_OUTFF_FF` D1 (setup 0.689::0.834, hold −0.164::−0.143). Same for ISERDESE2 Q (clock-to-out
from CLKDIV) on the RX side. The CLK/CLKDIV phase relationship stays outside nextpnr's model either
way (it is the BUFG pair's; equal routes in every image checked).

## 6. Benches

- `sim/hdmi/run.py repeater oserdes` at 6210a9a (OREG = 1; the bench instantiates hdmi_tx_phy directly, not tx_cdc): **all pass** (repeater_bit_exact,
  lock_glitch: every lane bit-exact, latency 102 bits; oserdes serialises_lsb_first).
- Broken variant (lane 1's oreg stage rotated by one bit): **inconclusive** — the run passed, but the
  file was restored while the job may still have been waiting for the shared lock, so it probably
  simulated the good file. Not re-run (time).
- Not run: tx_cdc / tx_clock_ctrl (B's, unchanged by this task), lane_align_eq (RX untouched).
