# Fanout and depth tools (closure plan A4)

The scripts behind the "A4" numbers in `docs/phases/07-results.md`: per-block
synthesis, sinks per net and logic depth per register, without P&R. They were
written as scratch tools and still use `build/tmp_a4/` as their work
directory (`OUT`/`ROOTDIR` at the top of the two shell scripts).

| script | what it does |
|---|---|
| `syn.sh [--rev REV] TOP TAG FILE...` | per-block `synth_xilinx -flatten`: stat, `ltp`, JSON for the scripts below |
| `fan.py JSON [regex]` | sinks (cell input pins) per net bit matching the regex; without one, the top 30 |
| `sinks.py JSON NET[bit]` | sink cells of one net, grouped by the net their output drives |
| `depth.py JSON [regex...]` | logic depth in front of each register's D/CE/R/S pins, like yosys `ltp` |
| `cone.sh TAG TOP "FILES" regprefix...` | `ltp` of the fan-in cone of the registers matching each prefix |
| `wsta.py CELLS_SIM JSON [N] [regex...]` | per-endpoint delay with the cells' `specify` figures (no routing); `DUMP=file` writes every endpoint, `EXCL=regex` ignores start registers. Judge depth with it: block `ltp` moves ±2 under abc9 area recovery |
