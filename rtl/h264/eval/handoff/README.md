# P&R hand-off package: closure plan steps 1 and 2

Runs nextpnr on a faster host, from an already-synthesised netlist. You need
no repository checkout and no other tools. `MANIFEST` says which netlist,
binary and options this package holds. The background is in
fpga-video-mirror `docs/phases/06b-results.md`, Run 4, "Diagnosis".

## Run it
Linux x86-64 with glibc ≥ 2.41 (Debian 13 or newer). Boost, libgomp and
the compression libraries are bundled in `bin/lib`. You need python3 for
`collect.sh`.

```bash
tar xzf <tag>.tgz && cd <tag>
./run.sh          # all three jobs; picks the concurrency from cores and RAM
./collect.sh      # writes results-<tag>.tgz
```
`run.sh` checks the package checksums first. Options:
- `JOBS="A B"` runs a subset;
- `PARALLEL=1|2|3` forces the concurrency;
- `NICE=` sets the nice level (default 10).

Each job needs ~1.1 GB while placing and ~1.8 GB while routing.

## The jobs
All three use the same netlist, seed and binary, so they reach the same
placement. Only the routing differs.

| job | what | stops |
|---|---|---|
| P | place only, `--write placed.json`: LUT density per 8×8 bin, post-placement Fmax | by itself (~15 min) |
| A | step 1: default router2 with `--router2-heatmap`; shows where the overuse sits at its lowest point | killed after router iteration 6 |
| B | step 2: router options from `ROUTER_B_ARGS`, plus the heatmap. If it routes, it writes `routed.json` and `top.fasm` | by itself, or killed if overuse rises 8 iterations in a row, or is not below 500 by iteration 40 |

Timeline: `run.log`. Per job: `out/<job>/pnr.log`.

## What to bring back
- `results-<tag>.tgz`: small. It holds the logs, router curves, heatmap
  summaries for iterations 1/5/6/last, LUT density and LUT sites.
- If job B routed: also `out/B/top.fasm`. `out/B/routed.json` is optional
  and large.

Put them in `build/handoff/<tag>/returned/` on the dev VM.
