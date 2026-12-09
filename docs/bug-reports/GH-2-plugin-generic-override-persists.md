# GH-2: ghdl-yosys-plugin: `-g` generic overrides persist across `ghdl` commands

**File at:** ghdl-yosys-plugin, https://github.com/ghdl/ghdl-yosys-plugin/issues.
**Duplicate check (2026-12-09):** no matching report found.

---

**Title:** `-gNAME=VAL` given to one `ghdl` command stays active for later `ghdl` commands in the same yosys session (error, or silently wrong generic)

## Description

In one yosys session, `ghdl -gN=2 ... -e a` leaves the override active
for later `ghdl` commands that pass no `-g`:

1. A later entity **without** a generic `N` fails to elaborate:
   `error: no generic "n" for -g`.
2. Worse, a later entity that **has** a generic `N` is silently
   elaborated with `N=2` instead of its default. The netlist changes and
   nothing is reported.

Separate yosys processes, or the same commands without `-g`, work.

## Reproducer

`a.vhd` (generic `N`):
```vhdl
library ieee;
use ieee.std_logic_1164.all;

entity a is
  generic (N : integer := 1);
  port (x : in std_logic; y : out std_logic);
end a;

architecture r of a is
begin
  y <= x when N = 1 else not x;
end r;
```

`b.vhd` (no generics):
```vhdl
library ieee;
use ieee.std_logic_1164.all;

entity b is
  port (x : in std_logic; y : out std_logic);
end b;

architecture r of b is
begin
  y <= not x;
end r;
```

`c.vhd`: identical to `a.vhd` with the entity renamed `c` (generic `N`,
default 1).

`run.sh`:
```sh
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
```

## Expected

The override applies only to the command it is given with. `b`
elaborates, and `c` gets its default `N = 1` (`y = x`).

## Actual

```
== -gN=2 for a, then b (no generics) in the same session: fails
error: no generic "n" for -g
ERROR: vhdl import failed.
== b alone: works
ok
== a, then b, without any -g: works
ok
== worse: c has its own generic N (default 1). Alone, N=1 (y = x):
  assign _0_ = 1'h1 ? x : _1_;
== after '-gN=2 ... -e a', the same 'ghdl c.vhd -e c' silently gets N=2 (y = not x):
  assign _0_ = 1'h0 ? x : _1_;
```

## Versions

- GHDL 6.1.0, built from source (tag `v6.1.0`, commit `4422d603`), mcode backend
- ghdl-yosys-plugin `c21051d6` (2026-11-02)
- Yosys 0.71+ (`b4c586fd3`)
- Debian 13, x86_64

## Workaround

One yosys process per entity that needs `-g`, writing RTLIL
(`write_rtlil`), then read all of them into the final session.
