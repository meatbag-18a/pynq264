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
- `SKIP_PLACE=1` skips job P (with `FLOW=reload`: reuses `out/P/placed.json`);
- `FLOW=reload` (the default) routes every variant from one placement,
  `FLOW=full` runs the whole flow per variant (see below). A package can set
  its own default in a `FLOW` file (`make_package.sh FLOW=full`). A package
  made with a shipped placement (`make_package.sh PLACED=`) has `FLOW=reload`
  and `SKIP_PLACE=1` (files `FLOW` and `SKIP_PLACE`): it places nothing. The
  environment still overrides both;
- `NICE=` sets the nice level (default 10);
- `STALL_MIN=n` kills a job whose log has not grown for n minutes while it
  packs or places: HeAP legalisation on an over-dense design can sit in one
  iteration indefinitely. The default is the package's `STALL_MIN` file
  (`make_package.sh STALL_MIN=`), else 25. A package of large placements
  sets it high (cp14d: 240): a healthy HeAP iteration of the combined
  design took up to 10 minutes on the host and prints nothing meanwhile. Once the router has started, the
  limit is `STALL_ROUTE_MIN` (default 180). A router iteration on a dense
  design is silent until it ends and can take well over 25 minutes.

## The jobs
- **Default, `FLOW=reload`:** P places once (or the package ships
  `out/P/placed.json`), and every variant routes `placed.json` with
  `--no-pack --no-place`. One placement feeds any number of router variants.
  - It needs a binary from fork `68242b5` on (vendor/nextpnr.md), which
    builds the measured delay matrix on a reloaded design. Checked on the
    host (packages `cp12r` and `cp14r`, `make_cp14r.sh`), overused wires
    after router iteration 1:

    | design | reloaded | full flow | |
    |---|---:|---:|---:|
    | H.264 core alone (run 4 netlist) | 72,066 | 72,014 | +0.1 % |
    | combined design (CP14, beta 0.45) | 86,367 | 86,849 | −0.6 % |

  - **With an older binary, use `FLOW=full`.** The openXC7 binary (`.orig`)
    never builds the delay matrix on a reloaded design (it is built before
    placement), so router2's A* runs on the fallback formula and run 4's
    netlist starts at 98.7k overused wires instead of 72.0k: no good for
    convergence comparisons. The fork binaries `f29e8ae` to `9935c3f`
    refuse a reloaded design outright (carry DI check).
  - Each router needs ~1.8-2.2 GB.
- **`FLOW=full`:** every variant runs the whole flow (pack, place, route)
  in its own window. Same netlist, seed and binary means the same
  placement, as in run 4. `run.log` confirms the placement against
  `EXPECT` (run 4's place-metrics line) for each variant timed at the
  netlist's clock. A variant with its own placer arguments (5th column)
  needs this flow.
  - Window **P** also places once and writes `out/P/placed.json`, which
    `collect.sh` uses for LUT density per bin.
  - Each job needs ~1.1 GB while placing and ~1.8 GB while routing; on a
    4-core, 32 GB host they all run in parallel.
- Packages made before the default changed (run4 to cp14) carry their own
  `run.sh` and behave as before.

`ROUTE_VARIANTS` (tab-separated: name, clock MHz or `-`, stop rule, router
arguments; optionally placer arguments for this variant, `FLOW=full` only;
optionally the expected number of overused wires after router iteration
1). The stop rule is `rule` (below) or `stopN`: stop after iteration N.

When a job's router finishes iteration 1, `run.log` gets one line with its
overused wires and, if the variant has an expected figure, the difference
and `PASS` (within 2 %) or `DIFFERS`. `collect.sh` copies these lines to
`summary/iter1.txt`.

The template:

| variant | router | clock | stops |
|---|---|---|---|
| A | default router2, step 1 (where the overuse sits at its lowest point) | netlist | killed after iteration 6 |
| B | `--router2-cong-mult 0.5 --router2-bb-expand-max 3`, step 2 | netlist | rule |
| C | `--router2-cong-mult 1.0 --router2-bb-expand-max 3` | netlist | rule |
| D | as B, timed at 75 MHz: fewer critical arcs ignore congestion (with `FLOW=full` it is also placed at 75 MHz, so its placement differs) | 75 MHz | rule |
| E | `--router2-cong-mult 0.5 --router2-bb-budget` | netlist | rule |

A variant with stop rule `place` is a **placement-only job**: it packs and
places with the placer arguments of its 5th column (`--no-route`), whatever
`FLOW` says, and writes `out/<v>/placed.json`, `place_metrics.txt` and
`place_hops.txt`. When it ends, `run.log` gets one line per clock with the
post-placement Fmax, with `PASS`/`FAIL` against the package's `GATES` file
(`make_package.sh GATES=`: lines of `<part of the clock name> <MHz>`), the
LUT positions occupied and, with `-o region`, where each region's cells
ended up. A package with only such variants has no job P. `collect.sh`
writes `summary/place.txt` (those lines), a LUT density map per placement
(`summary/<v>-lut-density.txt`) and puts every `placed.json` into
`results-<tag>.tgz`. Example: `make_cp14d.sh`.

A package can ship several placements (`make_package.sh PLACED="K65=... K50=..."`,
as `out/<name>/placed.json`); a variant's 7th column names the one it
routes (default `P`). Example: `make_cp12dr.sh`.

The rule kills a router if:
- overuse rises 8 iterations in a row;
- overuse is not below 500 by iteration 40;
- it reaches iteration 150.

Rule `slow` (for slow congestion growth, 0.25-0.35, which converges late: cp31 SC
routed at iteration 97) allows 16 rising iterations, overuse below 500 by
iteration 80, and stops at iteration 250.

Every variant writes `--router2-heatmap` CSVs. A variant that routes
writes `routed.json` and `top.fasm`.

Note: with `FLOW=reload`, a variant with its own clock gets its own copy of
`placed.json`, with the `target_freq` setting rewritten. A reloaded design
skips packing, which is where the XDC clock reaches the internal clock net.

## What to bring back
One file: `results-<tag>.tgz`. It holds:
- `summary/table.txt` (one line per variant: iterations, lowest overuse and
  where, routed, Fmax), the logs, heatmap summaries, LUT density and LUT
  sites;
- the `placed.json` of every placement made on the host (a few MB each);
- `out/<v>/top.fasm` of every variant that routed.

Put it in `build/handoff/<tag>_results/` on the dev VM.
