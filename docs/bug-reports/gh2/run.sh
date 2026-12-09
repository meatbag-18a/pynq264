#!/bin/sh
# GH-2: a -g generic override given to one `ghdl` command stays active for
# later `ghdl` commands in the same yosys session (error, or silently wrong generic).
cd "$(dirname "$0")"
echo "== -gN=2 for a, then b (no generics) in the same session: fails"
yosys -m ghdl -q -p "ghdl --std=08 -gN=2 a.vhd -e a; ghdl --std=08 b.vhd -e b; stat"
echo "== b alone: works"
yosys -m ghdl -q -p "ghdl --std=08 b.vhd -e b; stat" >/dev/null && echo ok
echo "== a, then b, without any -g: works"
yosys -m ghdl -q -p "ghdl --std=08 a.vhd -e a; ghdl --std=08 b.vhd -e b" >/dev/null && echo ok
echo "== worse: c has its own generic N (default 1). Alone, N=1 (y = x):"
yosys -m ghdl -q -p "ghdl --std=08 c.vhd -e c; write_verilog -noattr -" | grep "1'h"
echo "== after '-gN=2 ... -e a', the same 'ghdl c.vhd -e c' silently gets N=2 (y = not x):"
yosys -m ghdl -q -p "ghdl --std=08 -gN=2 a.vhd -e a; ghdl --std=08 c.vhd -e c; select -module c; write_verilog -noattr -selected -" | grep "1'h"
