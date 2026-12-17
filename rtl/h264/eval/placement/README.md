# Placement analysis and what-ifs (VM)

Tools to read a host placement on the VM, find what limits a clock, and try a placement change in minutes
instead of a host round trip. Developed on cp31 P7 (07-results "cp31 P7: what holds clk_core, and P7m"):
two unregioned DSPs moved by hand took clk_core after placement from 79.47 to 88.14 MHz.

The placer itself can't run on the VM (hours for the full design), but binding a complete placement and
running only the refinement (`-o place-from`, fork 4ed0f189) takes ~2.5 min and ~1.3 GB.

| Step | Tool | Time |
|---|---|---|
| 1. Bels of a placement (any `placed.json` from a host package's results) | `dump.sh <pkg> <placed.json> <out>` → `<out>.place`, `<out>.bels` | ~2 min |
| 2. Clock-focused measurement | `refine.sh <pkg> <out>.place <dir> <plan>` (FOCUS=core) | ~5 min |
| 3. The clock's worst paths, grouped, mapped to RTL and to region labels | `paths.py <dir>/place_metrics.txt <dir>/pnr.log <synth top.json> --labels <labels.tsv> --hops <dir>/place_hops.txt` | ~1 min |
| 4. A what-if: move cells | `edit.py <out>.place <out>.bels <edits.tsv> <new>.place`, then `refine.sh` on it | seconds + 5 min |
| 5. Ship it | `FOCUS=none refine.sh ...` → `<dir>/placed.json`, packaged with `make_package.sh PLACED="NAME=<dir>/placed.json"` | 5 min |

- `<pkg>`: the host package directory the placement was made with (`build/handoff/cpNN/`: binary with debug info,
  chipdb, `inputs/top.json`, `inputs/clock.xdc`). The netlist must be the same: names are the packed netlist's.
- `<plan>`: the floorplan the placement used (`rtl/h264/eval/floorplan/plan.py --args-all <plan>`); the
  refinement keeps cells in their regions.
- `<synth top.json>`: the synthesised netlist (`build/areafix/<netlist>/top.json`), for RTL source and net names.
- `<labels.tsv>`: `rtl/h264/eval/floorplan/check.sh <plan> <netlist>` (region labels; `-` = unconstrained).
- Everything heavy runs under `flock build/todo_heavy.lock` (the VM has OOM-crashed twice).

**How `dump.sh` works.** A reload run (`--no-pack --no-place --no-route --json placed.json`) binds every bel;
gdb stops it in `write_json_file` (`jsonwrite.cc:240`, a line breakpoint: LTO inlined the function) and
`dump_place_gdb.py` walks `ctx->cells` and writes `cell<TAB>tile<TAB>bel index`, the format of
`-o place-from`. The same script reads a core file of a hung run (select the frame holding `ctx`).

**Bel names → (tile, index).** tile = y · 187 + x on the xc7z020; the bel index depends only on the bel's
`<site>.<bel>` name within its tile type (DSP48E1: `DSP48_X0Y0` 6, `DSP48_X0Y1` 25). `edit.py` derives both
from the dump, so it can only target kinds of bels already used somewhere in the placement; a free site is a
bel name absent from `<out>.bels`. `-o place-from` re-checks the bel type.

**FOCUS=core** relaxes hdmi_in_clk to 12 ns and FCLK0 (`--freq`) to 40 MHz so that clk_core's paths lead the
place-metrics list; clk_core's own constraint is unchanged. Don't ship a FOCUS=core placement (its refinement
optimised for the relaxed clocks).

**Reading the result.** paths.py's Fmax per group is the placement estimate. Routing has added 9–22 % to
clk_core paths so far, most on long hops between unconstrained or wrongly regioned cells. Before a host
package, run the pre-flight audit: `rtl/h264/eval/floorplan/audit.py <labels.tsv> <synth top.json>`.

**Chipdb changes move bel indices.** `.place` files hold tile + bel *index*; a chipdb with new sites (e.g.
`chipdb-…-dspsdf-bufr.bin`, 2026-12-16: four BUFR bels per HCLK_IOI3 tile) shifts some indices (there: IDELAYCTRL
4 → 8). Re-run `dump.sh` with the package/chipdb you will refine with; placed JSONs (bel names) are unaffected.
