# P&R hand-off package: closure plan steps 1 and 2

This package runs nextpnr on a faster host, starting from an
already-synthesised netlist. It needs no repository checkout and no other
tools. `MANIFEST` lists the netlist, binary and options it holds. Background:
fpga-video-mirror `docs/phases/06b-results.md`, Run 4, "Diagnosis".

## Run it
Requirements:
- Linux x86-64 with glibc ≥ 2.41 (Debian 13 or newer);
- GNU `screen` (optional: `NO_SCREEN=1` runs everything in the background);
- python3, for `collect.sh`.

Boost, libgomp and the compression libraries are bundled in `bin/lib`.

```bash
tar xzf <tag>.tgz && cd <tag>
./run.sh                 # checks the checksums, starts screen session cp-<tag>
screen -r cp-<tag>       # watch: Ctrl-a " lists windows, Ctrl-a d detaches
tail -f run.log          # or just the timeline
./collect.sh             # once run.log says "all jobs done": results-<tag>.tgz
```

The screen session has these windows:
- `ctl`: the controller;
- `P`: placement;
- one window per router variant, showing its live log.

A finished window stays open until you close it with Ctrl-a k.

Options:
- `VARIANTS="A B"` runs a subset;
- `PARALLEL=n` sets how many routers run at once. The default is the
  smaller of the core count and RAM/3 GB, capped at the number of
  variants;
- `SKIP_PLACE=1` reuses an existing `out/P/placed.json`;
- `NICE=` sets the nice level (default 10).

## The jobs
1. **P** places once (`--no-route`) and writes `out/P/placed.json`. Run 4's
   placement took ~12 min on a fast host. If `EXPECT` exists, its line
   (the post-placement checksum of the reference run) must appear in
   P's log; `run.log` says whether the placement reproduced.
2. **Every variant in `ROUTE_VARIANTS`** then routes that same placed design
   (`--no-pack --no-place`), in parallel. Each router needs ~1.8 GB.
   Reloading keeps every cell on its site. The router result can differ
   slightly from a single uninterrupted run, which doesn't matter for
   comparing variants.

`ROUTE_VARIANTS` (tab-separated: name, clock MHz or `-`, stop rule, router
arguments):

| variant | router | clock | stops |
|---|---|---|---|
| A | default router2, step 1 (where the overuse sits at its lowest point) | netlist | killed after iteration 6 |
| B | `--router2-cong-mult 0.5 --router2-bb-expand-max 3`, step 2 | netlist | rule |
| C | `--router2-cong-mult 1.0 --router2-bb-expand-max 3` | netlist | rule |
| D | as B, timed at 75 MHz: fewer critical arcs ignore congestion | 75 MHz | rule |
| E | `--router2-cong-mult 0.5 --router2-bb-budget` | netlist | rule |

The rule kills a router if:
- overuse rises 8 iterations in a row;
- overuse is not below 500 by iteration 40;
- it reaches iteration 150.

Every variant writes `--router2-heatmap` CSVs. A variant that routes
writes `routed.json` and `top.fasm`.

Note: a variant with its own clock gets its own copy of `placed.json`,
with the `target_freq` setting rewritten. A reloaded design skips packing,
which is where the XDC clock reaches the internal clock net.

## What to bring back
- `results-<tag>.tgz`: small. It holds `summary/table.txt` (one line per
  variant: iterations, lowest overuse and where, routed, Fmax), the logs,
  heatmap summaries, LUT density and LUT sites.
- For every variant that routed: `out/<v>/top.fasm`.

Put them in `build/handoff/<tag>/returned/` on the dev VM.
