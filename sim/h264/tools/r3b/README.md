# sim/h264/tools/r3b: R3b measurement tools

Used for the R3b note in `docs/phases/06b-results.md`. Run them from
anywhere in the repo after `source pynq/env.sh`. Output goes to
`build/h264/r3b/`.

| Tool | What | Run |
|---|---|---|
| `s1_eq.sh [REV]` | Old-vs-new S1 check (`s1_eq_tb.v`): 40 frames of random / smooth / flat content, QP 0–51, 1×1 to 5×3 MBs, random gaps. Compares `s1_intra` at git revision REV (default `4e22ae0`, pre-R3b) with the working tree: every MB record, the three costs and each mode's SAD must be identical. About 20 s of CPU. | `sim/h264/tools/r3b/s1_eq.sh` |
| `s1_cyc.sh [REV]` | S1 cycles/MB on its own, steady state (`s1_cyc_tb.v`): 20×4 MBs, source always valid, records always taken, S2 done at once. Working tree, or REV. Seconds. | `sim/h264/tools/r3b/s1_cyc.sh`, `... 4e22ae0` |
| `synth.sh [--rev REV] TOP TAG FILE...` | yosys `synth_xilinx -flatten` of one top (FILEs relative to `rtl/h264`, or `rtl/h264` at REV). Prints the cell counts, LUT1–6 total and the depth proxy: the longest LUT/CARRY4/MUXF path with FFs and RAMs removed (`ltp`). Refuses to start below 2 GB available, kills yosys above 1.2 GB RSS. Takes 2–5 min; one run at a time on the shared VM. | `sim/h264/tools/r3b/synth.sh s1_intra s1 s1/s1_intra.v s1/s1_sad64.v` |

Other tops: `s2_ipred TAG s2/s2_ipred.v`, and s2_xform with every
`s2/s2_*.v` except `s2_ipred.v`. `DEFS=-DFOO` passes defines to
`read_verilog`.

More environment options:
- `RSS_MAX_KB` raises the RSS cap. The steps 8–9 per-block runs kept the
  default; a whole-core run would use 2000000, with ≥ 3 GB available.
- `HIER=1` keeps the hierarchy, giving one `stat` per module plus the
  `-top` totals; no `ltp`.
- `LIBS="f1.v f2.v"` reads those files as black boxes. This is how the
  `h264_core` glue was measured.
