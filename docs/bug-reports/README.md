# Bug reports for upstream tools

Ready-to-file reports for the toolchain bugs in
[../vendor-bugs.md](../vendor-bugs.md). Each has a self-contained
reproducer (also as files in `gh1/`, `gh2/`, `gh3/`; run
`source pynq/env.sh` first, then `docs/bug-reports/ghN/run.sh`).

| ID | Report | File at | Status |
|---|---|---|---|
| GH-1 | [std_logic_signed `=` integer: synth ≠ sim](GH-1-ghdl-synth-signed-eq.md) | [ghdl/ghdl](https://github.com/ghdl/ghdl/issues) | not filed |
| GH-2 | [`-g` overrides persist across `ghdl` commands](GH-2-plugin-generic-override-persists.md) | [ghdl/ghdl-yosys-plugin](https://github.com/ghdl/ghdl-yosys-plugin/issues) | not filed |
| GH-3 | [`ghdl -read` + Verilog instance with generics crashes](GH-3-plugin-read-generics-crash.md) | [ghdl/ghdl-yosys-plugin](https://github.com/ghdl/ghdl-yosys-plugin/issues) (maybe as a comment on #136) | not filed |

All three are GHDL-project bugs: ghdl-yosys-plugin is maintained by the
GHDL project, not by YosysHQ, and Yosys itself is not at fault.
Duplicate checks were done on 2026-12-09; check again before filing.
Each report has its own "Versions" section.
