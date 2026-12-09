# GH-3: ghdl-yosys-plugin: `ghdl -read` + Verilog instance of a VHDL entity with generics crashes

**File at:** ghdl-yosys-plugin, https://github.com/ghdl/ghdl-yosys-plugin/issues.
The crash is raised in libghdl (`src/vhdl/libghdl/libghdl_synth.adb`), so
the maintainers may move it to ghdl/ghdl.

**Duplicate check (2026-12-09):** related open reports:
- ghdl-yosys-plugin#136, "Mixed synthesis with a Verilog top-level fails
  when parameters are specified";
- ghdl-yosys-plugin#46 (mixed-language interop "only without generics").

Case (b) below crashes **without** any parameter, which #136 doesn't
cover. Consider posting this as a comment on #136 rather than a new issue.

---

**Title:** `ghdl -read`: Verilog instance of a VHDL entity with a generic and no parameter override raises CONSTRAINT_ERROR (libghdl_synth.adb:368); a larger design raises STORAGE_ERROR

## Description

`ghdl -read` loads VHDL so that Verilog can instantiate it. During
`hierarchy`, libghdl crashes when a Verilog module instantiates a VHDL
entity that has generics:

- **(b) No parameter override:** `raised CONSTRAINT_ERROR :
  libghdl_synth.adb:368 index check failed`. The minimal reproducer
  below shows this.
- **(a) With an override, in a larger design:** `raised STORAGE_ERROR :
  stack overflow or erroneous memory access`. The design has two
  entities from the hardh264 encoder, one with `#(.TOGETHER(1))` and one
  without generics. A minimal entity with an override alone works and
  gives the right netlist, so (a) depends on the design; it is
  included as found.

**Likely cause of (b).** At `libghdl_synth.adb:368`, `if Idxes
(Inter_Pos) /= -1` indexes the per-generic override table by the
generic's position. When the instance passes no parameters, `Idxes`
appears to be empty, so `Idxes (0)` fails the index check. A range
check on `Inter_Pos` (treat "no entry" as "not set by position") would
probably fix it.

## Reproducer

`g.vhd` (generic `N`):
```vhdl
library ieee;
use ieee.std_logic_1164.all;

entity g is
  generic (N : integer := 1);
  port (x : in std_logic; y : out std_logic);
end g;

architecture r of g is
begin
  y <= x when N = 1 else not x;
end r;
```

`p.vhd` (no generics, control):
```vhdl
library ieee;
use ieee.std_logic_1164.all;

entity p is
  port (x : in std_logic; y : out std_logic);
end p;

architecture r of p is
begin
  y <= not x;
end r;
```

`top_override.v`:
```verilog
module top_override (input x, output y);
  g #(.N(2)) u (.x(x), .y(y));
endmodule
```

`top_default.v`:
```verilog
module top_default (input x, output y);
  g u (.x(x), .y(y));
endmodule
```

`top_plain.v`:
```verilog
module top_plain (input x, output y);
  p u (.x(x), .y(y));
endmodule
```

For (a), `hardh264/` holds `h264dctransform.vhd` and `h264quantise.vhd`
unmodified from https://github.com/bcattle/hardh264 at `ce5e6c47` (BSD
3-clause; SHA-256 `f2a3dd94…988c` and `3e7df8fb…a693`), plus `wrap.v`:
```verilog
module wrap (input clk, input en, input [15:0] x, output v1, output [15:0] y1, output v2, output [11:0] z);
  wire dcco;
  h264dctransform #(.TOGETHER(1)) dct (.CLK2(clk), .RESET(1'b0), .ENABLE(en), .XXIN(x), .VALID(v1), .YYOUT(y1), .READYO(1'b1));
  h264quantise q (.CLK(clk), .ENABLE(en), .QP(6'd28), .DCCI(1'b0), .YNIN(x), .ZOUT(z), .DCCO(dcco), .VALID(v2));
endmodule
```

`run.sh`:
```sh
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
```

## Expected

All four elaborate. `top_default` gets `N = 1` (`y = x`).

## Actual

```
== top_override (g.vhd)
== top_default (g.vhd)
raised CONSTRAINT_ERROR : libghdl_synth.adb:368 index check failed
== top_plain (p.vhd)
== (a) larger design: two hardh264 entities (BSD, github.com/bcattle/hardh264
   ce5e6c47), one with a generic override, one without: STORAGE_ERROR
raised STORAGE_ERROR : stack overflow or erroneous memory access
```

(No output means it elaborated; `top_override` correctly gives
`y = ~x`.)

## Versions

- GHDL 6.1.0, built from source (tag `v6.1.0`, commit `4422d603`), mcode backend
- ghdl-yosys-plugin `c21051d6` (2026-11-02)
- Yosys 0.71+ (`b4c586fd3`)
- Debian 13, x86_64

## Workaround

Elaborate each VHDL entity on its own (`ghdl ... -e <entity>`, with `-g`
as needed, one yosys process each; see GH-2), write RTLIL, and read the
RTLIL into the Verilog session instead of using `ghdl -read`.
