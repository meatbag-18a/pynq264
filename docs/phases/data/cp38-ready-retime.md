# cp38r: registered s2_xform input ready (s2_ipred -> s2_xform ready loop) — 2026-12-17

Brief: `docs/prompts/agent-cp38-ready-retime.md`. Commit **9b265f7** (RTL + BUG variant). Netlist
`build/areafix/cp38r_dsp` (synth.rev: `mode_a_top, rtl/h264 from 9b265f7, FE_STANDIN=- STATUS_GP0=1,
CORE_DEFS='-DSAD_DSP -DPACC_DSP' DIAG=2 MMCM_BW=default`, not dirty; `top.xdc` = hdmi + mode_a xdc, same as cp36's).
Main synthesised the same commit into `build/areafix/cp39_dsp` (packaged as cp39); its synth.stat is identical to
cp38r_dsp's and its wsta dump matches cp38r_dsp's at all 3493 endpoints.

## The path (RTL)

R25's critical clk_core path: `u_ip.out_blk` (register) -> s2_fwd `slot_ok = in_row != 0 || !slot_busy[in_blk]`
(24:1 mux of `in_tog ^ out_tog`) and `occ != 16` -> `in_ready` -> back into s2_ipred as `out_ready` ->
`adv = !out_valid || out_ready` -> `pn_row` -> `pb_row` -> the p_mc prediction-buffer BRAM `u_p.u_mc.lm` read
address. Three regions (u_ip, u_x, P-cluster) in one combinational path. All of `in_ready`'s inputs were
registers (`in_rows`, `cf_rd_cnt`, `in_row`, the slot toggles, `in_blk`), so the loop closed on the s2_ipred side
only through the in_blk mux.

## The change (9b265f7)

- `rtl/h264/s2/s2_fwd.v` (header + lines ~51-75, SIM block at the end): the room test is a register `rdy_r`
  computed one clock ahead, exactly: `occ' = occ + acc - cf_rd` is 16 iff `(occ == 16 || (occ == 15 && acc)) &&
  !cf_rd`. New parameter `SLOT_CHECK` (default 1): `in_ready = rdy_r && (SLOT_CHECK == 0 || slot_ok)`. SIM checks:
  `rdy_r == (occ != 16)` every cycle, and with SLOT_CHECK = 0 no row 0 is accepted into an owned slot.
- `rtl/h264/s2/s2_xform.v`: passes `SLOT_CHECK` down; `u_fwd.n_err` added to `sim_n_err`.
- `rtl/h264/h264_core.v:475`: `s2_xform #(.SLOT_CHECK(0)) u_x`. The slot test is redundant in the core: s2_ipred
  never picks a block whose bit in `outs` is set, and `outs` is cleared only when the block's recon is
  transferred on ro_*, which is after s2_xform's `free` (recon written into the recon FIFO). So in the core
  `x_ready` is the flop `rdy_r` alone (named `enc.core.u_ip.out_ready` in the netlist). The slot toggles
  (`in_tog`/`out_tog`, 48 FF) become dead logic and are removed by synthesis.
- `sim/h264/s2_broken.py`: variant `RDY` (`S2_BROKEN_RDY`: `rdy_r` ignores the row accepted in the same cycle,
  i.e. the ready one clock late).

Behaviour: cycle-identical (exact register, and the slot test never fires in the core); confirmed by the A/B
regression below (FRAME lines incl. clk2 equal in 54/54).

Nothing from HANDOVER §4.2 touched (lseq[0] copies, kpar LUT-RAM, s2_inv candidate set, s2_ldc_rep, s2_quant Qs/Db,
coefbuf mi_ready, p_mc sl copies all unchanged). No region change: plan **D93j** stays.

## Gates

| gate | result |
|---|---|
| `sim/h264/run.py s2_xform` | 6/6 pass, checker errors 0 (incl. the new rdy_r exactness check) |
| `sim/h264/s2_broken.py` (all 12 variants incl. new RDY) | all caught; RDY 3/3 tests fail (rdy_r check and `s2.cf_fifo: write when full`) |
| `sim/h264/run.py s2_ipred intra` | s2_ipred 5/5, intra 5/5 pass |
| `sim/h264/ipred_broken.py` | all caught except `S1_BROKEN_PACC` (0/1): expected, it is a no-op without `-DPACC_DSP` (script header) |
| `sim/h264/run.py core` | **9/9 pass** (t1-t9; the core SIM checkers incl. the new owned-slot check stay 0) |
| `sim/hardh264/regress.py --quick --profile new --ab` | **54/54 pass**, A/B identical: streams, recon and FRAME lines (bytes, qp, **clk2**) — cycle delta **0**. A = `build/cp38r/vl_new/tb_core` (9b265f7), B = `build/cp38r/base/vl/tb_core` (84e71f9's rtl/h264). Results `build/h264/regress/cp38r_quick_ab/` |

## Synthesis (cp38r_dsp vs cp36_dsp)

LUT 35294 -> 35126 (**-168**), FF (FDRE+FDSE) 31392 -> 31345 (-47), CARRY4 -3, MUXF7 +12, MUXF8 +1, DSP and BRAM
unchanged.

## wsta (per endpoint, `wsta_dump.json` in both netlists)

| endpoint | cp36_dsp | cp38r_dsp |
|---|---|---|
| `u_ip.p0_row`, `u_ip.out_blk` (were behind in_ready) | 2698 from `u_x.u_fwd.in_rows` | 1592 (not from u_x any more) |
| `u_ip.out_qp` CE | 2276 from `u_x.u_fwd.in_rows` | 777 from `out_ready` (the rdy_r flop) |
| new `rdy_r` (`u_ip.out_ready`) D | — | 2260 from `u_x.co_issued` (u_x-internal: cf_rd via the port arbiter) |
| `u_x.u_inv.pm2/pm3` WE | 2948 from `u_x.u_fwd.in_rows` | 1364 |
| `u_p.u_mc.lm` ADDRARDADDR (worst) | 3787 from `u_ip.ki16[0]`, 8 LUTs | 3960 from `u_ip.kseq[0]`, 8 LUTs |
| `u_ip.p0_last` | 4055 | 4200 |
| `u_ip.p0_c` | 2984 (7 LUTs) | 3490 (8 LUTs) |

The worst `lm` address path is u_ip-internal in both netlists (picker -> `pn_blk`/`pb_row`), same LUT depth; the
`p0_c`/`p0_last`/`kiss`/`p0_*` shifts (+150...+500 ps, sources `h`/`kseq`) are in the picker cone, whose RTL is
unchanged and which gained no input (the change only makes `adv` shallower): abc9 remapping (the brief's ±2 levels).
Over all 2088 common `enc.core` endpoints: 180 worse by > 100 ps (2 by > 300: p0_c, u_mc.psel), 166 better by
> 100 ps. Worst enc.core endpoints: u_s1.dbm/dbc 5263 -> 5200, u_p.dmvx/dmvy 4803 = 4803, u_pk.a1_w 4629 -> 4695,
u_p.dskip/dinter 4399 =, u_s1 sad DSP B 4355 -> 4258, u_pk.e2_b 4223 =, u_ip.l_V 4215 =, u_ip.p0_last 4055 -> 4200.
No control synth run (the picker-cone shifts are not on the ready path; a routed run decides).

## Sibling of the same shape (not fixed)

`p_recwr`'s `rec_ready = ab || !a_v || (a_v && (!b_v || b_n - written < NSLOT))` (p_recwr.v:76-80) goes
combinationally into s2_ipred (`ro_ready = rec_ready`, `cap = ro_valid && rec_ready` -> outs, kdn, Rc, B/R RAM WE)
and on into s2_xform's recon FIFO read (`ro_rd_cnt`): u_wr -> u_ip -> u_x, three blocks. In wsta it shows as
`u_wr.w_slot` -> `u_ip.outs` / `B`/`R` WE / `kdn` (3.0-3.4 ns). Not on R25's critical path, and a registered
version needs `written`'s next value (not a one-line change), so left alone; a candidate if a routed run shows it.

## Not done / not verified

- check.sh D93j / audit.py on this netlist: not run by me (main ran them on cp39_dsp, same RTL: findings as cp36's).
- No placement/routing (not on the VM): whether R25's ~11 ns routed loop is gone is for the host run of cp39.
- No control synth for the picker-cone wsta shifts.
