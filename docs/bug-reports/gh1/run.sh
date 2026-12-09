#!/bin/sh
# GH-1: std_logic_signed "=" (vector, integer): simulation vs ghdl --synth
set -e
cd "$(dirname "$0")"; rm -rf w1 w2; mkdir w1 w2
F="--std=08 -frelaxed -fsynopsys"
echo "== RTL simulation"
ghdl -a $F --workdir=w1 eq.vhd tb.vhd
ghdl --elab-run $F --workdir=w1 tb
echo "== ghdl --synth netlist"
# the emitted netlist repeats the design's std_logic_arith/std_logic_signed
# use clauses, which clash with its own numeric_std use: drop them
ghdl --synth $F --workdir=w1 --out=vhdl eq \
  | sed -E '/use ieee\.std_logic_(arith|signed|unsigned)\.all;/Id' > eq_synth.vhd
sed -n '/architecture/,$p' eq_synth.vhd
echo "== netlist simulation"
ghdl -a $F --workdir=w2 eq_synth.vhd tb.vhd
ghdl --elab-run $F --workdir=w2 tb
