# cp32: clk_core limits (sub-agent, 2026-12-16)

Brief: `docs/prompts/agent-cp32-core-timing.md`. Start: netlist `build/areafix/cp30_dsp`, plan D93,
cp31 E7 routed clk_core 72.33 MHz. Output: netlist **`build/areafix/cp32_dsp`** (synth.rev: rtl/h264 from
4ad7a68, not dirty; `top.xdc` written) and plan **D93e**. Nothing here was placed or routed: the numbers are
yosys / wsta (cells' specify delays, no routing) and plan.py / check.sh only.

## Changes

| commit | files | what |
|---|---|---|
| 0c0390d | `rtl/enc/enc_nalwr.v` (AW section), `sim/enc/broken.py` | item 1: issue from registers |
| f0c7f11 | `rtl/h264/p/p_refwin.v` (div3 tables, wpl, csl) | item 2: no unregistered div3 DSPs |
| 6161a8e | `rtl/h264/eval/floorplan/plans.py` | item 3: plan D93e |
| 4ad7a68 | `rtl/enc/enc_top.v` | E8 finding (main): hard reset registered once |

**Item 1, enc_nalwr.** `avail = alloc_w - sent_w` (29-bit) → `big` → `issue` → CE of the AW registers is
replaced by: `avail_r` (DAT_AW+2 bits, since alloc_w - sent_w ≤ d_level) kept with the same events (beat +1,
issue −blen, as cap_audio e5b22ed); the burst decision `cand_r = outst_ok && (big || flush)` and its length
`blen_r` registered from the previous clock's state. That is safe: issue needs `!awvalid`, so no issue
happened in the clock before (sent_w, aw_p, aroom unchanged), and otherwise avail only grows and the
outstanding count only falls; a flush decided in the last F_CLOSED clock writes allocated beats of the closed
frame. `issue = !awvalid && !clr && !stop && cand_r` is one LUT of registers. Bursts start at most one clock
later (NAL ≤ 240 Mb/s: irrelevant). AXI rules unchanged (≤ 16 beats, no 128-byte crossing, ≤ 8 outstanding,
flush at close). SIM-only check: `avail_r == alloc_w - sent_w` every clock ($fatal). New broken variant
`NAL_AVAIL` (avail_r decremented by blen − 1); broken.py now also counts a `$fatal` stop as caught.

**Item 2, p_refwin.** The two div3 multiplies yosys put on DSP48E1s without registers (`wpl` from
`enc.core.r_w`, `ctr3` from `c_y`) are gone: `wpl <= wpl_of(fw)` (table of ceil(2w/3), 7-bit input, every
clock from u_win's own `fw`, so valid one clock after start; first use is refill data or a luma read, many
clocks later) and `csl = mod3_7(c0_y[9:3])` (ctr3 was only used for csl). Both tables checked equal to the
div3 forms for all 128 inputs. DSP48E1 82 → 80. The other div3 DSPs (l0_w3, tr3 per row, wq3) are fed by u_win
registers and are unchanged.

**Item 3, plan D93e** = D93 + one region for the four AXI masters at x 53–59, y 0–100: the CLB columns 53,
54, 57 between the PS and BRAM column 59 (nalwr's data FIFO), where P7 put most of their cells beside the
HP2 (refrd, nalwr) / HP3 (feeder, recwr) pins. It overlaps the P cluster only on BRAM column 59. In P7,
nalwr's AW registers sat at x 92–132 (one hop through the capture rectangle); the region keeps them at the PS.

Region options (D93e, the core's; the package adds `-o region=b.:119,0,183,103 -o region=fe.:119,0,183,103`
as check.sh does):

```
-o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:93,10,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:143,104,186,156 -o region=enc.core.u_feed.:143,104,186,156 -o region=enc.core.u_sh.:143,104,186,156 -o region=ps.cap.:119,0,183,103 -o region=enc.seq.:58,0,97,124 -o region=enc.nalwr.:53,0,59,100 -o region=enc.feeder.:53,0,59,100 -o region=enc.recwr.:53,0,59,100 -o region=enc.refrd.:53,0,59,100
```

plan.py on P7 (cp31, `build/cp32/p7.pkl` from pnr_index.py): new region 1134 of 2328 LUT positions (49 %),
1 of 19 BRAM; BRAM tightest set 40 of 48 sites (17 % spare), DSP 41 of 48 (15 %, as D93); combined fill 66 %
(device 67 %, no tile above 80 %). Still unconstrained (as in D93): enc.core.u_cb (612 positions), u_wr (345),
enc.core top-level registers, s1a_ LUT-RAM, enc.regs, enc.idx.

**E8 finding (main's message), enc_top.** The clk_core reset synchroniser (`rtl/top` `rcore`, a 16-FF
reset_sync) has no hierarchical cell names after yosys (`$auto$ff.cc:337:slice$…`), so it is labelled by vote
(`b.`, from the MMCM lock side) and placed in the capture rectangle; its output fanned out to 184 loads through
LUTs. Now `enc_top` registers it once (`rst_q`, init 1) and every core-clock block (seq, core with core_rst,
feeder, refrd, recwr, nalwr) uses `rst_q`: the whole domain sees the same reset one clock later, and the
synchroniser's only load is one register (a reg → reg hop with no logic). Not done (outside the edit list):
in `rtl/top`, giving the synchroniser a name that a region prefix can match (e.g. instantiate it inside
`enc_top`, or name the instance `enc_rst` and add `-o region=enc_rst:none` / a core-side region); a region
option on the current `$auto$…` names would not survive a re-synthesis.

## Timing (wsta, no routing; cp30_dsp → cp32_dsp, per endpoint)

| endpoint | cp30 | cp32 |
|---|---|---|
| enc.nalwr.sent_w (E7's routed limit, from alloc) | 4738 ps | 1975 ps |
| enc.nalwr.aw_p | 3413 | 1012 |
| enc.nalwr.avail_r / cand_r (new) | – | 2525 / 2140 |
| enc.nalwr worst now: space_ok (unchanged) | 3029 | 3029 |
| enc.core.u_win.wpl (new FF, from fw) | – | 2429 |
| enc.core.u_win.c1_l (new endpoint, was via the DSP) | – | 1476 |
| enc.core.u_win.l_ra[*] | 2881 (from a DSP register) | 3020 (from the wpl FF) |
| enc.rst_q (new) | – | 303 |

`l_ra`: same LUT/carry multiply (the `l1_lq * wpl` sites are LUT/CARRY4 in both netlists); the start moved
from inside the old div3 DSP to the `wpl` FF (+139 ps modelled, 3.0 ns, far from the 5.26 ns worst).
Netlist worst enc/core endpoints (cp32): u_s1.dbm/dbc .R 5263 (cp30 5200), u_p.dmvx/dmvy .R 4803 (4803),
u_pk.a1_w 4485 (4546), u_p.dskip/dinter 4399 (4399). No endpoint ≥ 3000 ps got more than 300 ps worse.
Endpoints in untouched blocks moved by up to +266 ps (u_cavlc.q1_l0, u_ip.p0_mode 3849 → 4092,
u_p.me_ly_x); the first cp32 synthesis (before 4ad7a68) had different untouched endpoints moved instead
(u_ip.p0_c +242, u_cavlc.q1_c0 +237): abc's run-to-run remapping. A control synthesis was not run.

## Area (synth.stat, cp30_dsp → cp32_dsp)

LUT 33739 → 33835 (+96), FF 30143 → 30179 (+36), CARRY4 3229 → 3223, DSP48E1 82 → 80, RAMB36E1 63, RAMB18E1 6,
SRL16E 113 → 111, MUXF8 7 → 5.

## Gates

All run on the VM (heavy ones under `flock build/todo_heavy.lock`, nice 19):

- `sim/enc/run.py nalwr nalwr_bram feeder`: pass (after 0c0390d); `enc_stub cdc refstore nalwr feeder`: 9/9,
  3/3, 4/4, 6/6, 4/4 pass (after 4ad7a68).
- `sim/enc/broken.py` (all 19 variants incl. the new NAL_AVAIL): all caught, after 0c0390d and again after
  4ad7a68. NAL_AVAIL is caught by the SIM invariant check (`$fatal`); whether the benches alone would see it
  was not tested.
- `sim/enc/run.py pl enc_core core_ref`: pl 2/2, enc_core 4/4, core_ref 1/1 pass, after 0c0390d+f0c7f11 and
  again after 4ad7a68.
- `sim/h264/run.py p_refwin` 2/2, `p_s1` 3/3 pass; `run_variant.py p_refwin BUG=1..4` all fail (as they must);
  `RW_ODDX=1 ... ODDX=1 --expect-pass` passes, `ODDX=1 BUG=7` fails.
- `sim/hardh264/regress.py --quick --profile new --ab`: **54/54 passed**, A/B identical (streams,
  reconstructions, FRAME lines incl. cycle counts) between `build/cp32/vl_new/tb_core` (f0c7f11) and
  `build/cp32/base/vl/tb_core` (dff8b4f's rtl/h264); results `build/h264/regress/cp32_refwin/`. Cycle delta 0.
  (enc_top's rst_q is outside the core model: covered by the enc benches above.)
- Synthesis: `build/areafix/cp32_dsp`, synth.rev "rtl/h264 from 4ad7a68" (not dirty), wsta dump
  `build/areafix/cp32_dsp/wsta_dump.json`.
- `check.sh D93f cp32_dsp` (main's D93f = D93e + capture y 0–95 + u_cavlc/u_feed/u_sh at 151,96,186,156):
  76945 of 76984 cells labelled; every region's cells constrained (enc.nalwr. 1080 incl. its RAMB36,
  enc.feeder. 603, enc.recwr. 223, enc.refrd. 197). DSP / RAMB with no label (`build/cp32/unlab.py`): 2 DSP +
  10 RAM, **none of a regioned block**: u_wr's `b_n` multiply (p_recwr.v:95, maccmap) and 4 `u_wr.bk` RAMB36,
  `h264_core.v:583` multiply (r_nmb), `enc.core.cx1/cx2/s1f` RAMB36, `u_cb.cbm`, `enc.idx.mem` (RAMB18). The two
  u_win div3 DSPs are gone. The reset synchroniser chain is still labelled `b.` (its names are `$auto$`).

Options (`plan.py --args-all D93f`):

```
-o region=b.:119,0,183,95 -o region=fe.:119,0,183,95 -o region=enc.core.u_s1.:0,105,57,156 -o region=enc.core.u_win.:58,0,97,124 -o region=enc.core.u_psad.:58,0,97,124 -o region=enc.core.u_p.u_me.:58,0,97,124 -o region=enc.core.u_p.u_mc.:58,0,97,124 -o region=enc.core.ly_:58,0,97,124 -o region=enc.core.psad_:58,0,97,124 -o region=enc.core.u_p.:58,95,97,140 -o region=enc.core.u_x.u_q.:68,0,118,60 -o region=enc.core.u_x.u_fwd.:68,0,118,60 -o region=enc.core.u_x.u_ldc.:68,0,118,60 -o region=enc.core.u_x.:93,10,118,104 -o region=enc.core.u_ip.:58,105,118,156 -o region=enc.core.u_mbw.:119,104,150,156 -o region=enc.core.u_pk.:119,104,150,156 -o region=enc.core.u_arb.:119,104,150,156 -o region=enc.core.u_cavlc.:151,96,186,156 -o region=enc.core.u_feed.:151,96,186,156 -o region=enc.core.u_sh.:151,96,186,156 -o region=ps.cap.:119,0,183,95 -o region=enc.seq.:58,0,97,124 -o region=enc.nalwr.:53,0,59,100 -o region=enc.feeder.:53,0,59,100 -o region=enc.recwr.:53,0,59,100 -o region=enc.refrd.:53,0,59,100
```

u_wr region (main's question), plan.py emulation on P7: `enc.core.u_wr.` at 53,0,59,104 or 53,65,59,104 takes
349 LUT positions (15 % / 38 %) but brings the BRAM tightest set to 44 of 48 (8 % spare, below 15 %), and the
strip has no DSP site, so its `b_n` DSP would stay free. Not recommended there; a better route is an RTL change
in p_recwr (`b_n` as a running row-start address, no multiply), not done.

## Not done

- Item 4 RTL (u_p.c4 → p_pdec, u_wr.b_n → s2_ipred, co_issued → qd_p, the feeder / pix_ready loop): not
  changed. The feeder now has a region beside the PS edge where s1a_ sits; whether its loop returns is for a
  route to show.
- Regions for u_wr, u_cb, the enc.core top level (a catch-all prefix), enc.regs, enc.idx: not added.
- Plan C's SC limit (u_x.u_fwd.in_rows → u_mc.lm): not looked at.
- No placement or routing; the P7-based checks use cp31's placement of the cp30 netlist.
