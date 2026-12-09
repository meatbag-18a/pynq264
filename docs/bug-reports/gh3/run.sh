#!/bin/sh
# GH-3: `ghdl -read` + a Verilog module instantiating a VHDL entity that has
# a generic crashes libghdl during `hierarchy`, with or without an override.
cd "$(dirname "$0")"
for t in top_override:g.vhd top_default:g.vhd top_plain:p.vhd; do
  top=${t%%:*}; vhd=${t#*:}
  echo "== $top ($vhd)"
  yosys -m ghdl -q -p "ghdl -read --std=08 $vhd; read_verilog $top.v; hierarchy -top $top; stat" 2>&1 \
    | grep -E "raised|ERROR|Number of cells|error" | head -3

done
echo "== (a) larger design: two hardh264 entities (BSD, github.com/bcattle/hardh264"
echo "   ce5e6c47), one with a generic override, one without: STORAGE_ERROR"
cd hardh264
yosys -m ghdl -q -p "ghdl -read --std=08 -frelaxed -fsynopsys h264dctransform.vhd h264quantise.vhd; read_verilog wrap.v; hierarchy -top wrap" 2>&1 \
  | grep -E "raised|ERROR" | head -3
