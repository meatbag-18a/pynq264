# GH-1: `ghdl --synth`: `std_logic_signed` `"="` with an integer disagrees with simulation

**File at:** GHDL, https://github.com/ghdl/ghdl/issues (synthesis).
**Duplicate check (2026-12-09):** no matching report found. Related but
different: ghdl#3542 (narrowing resize drops the sign bit) and ghdl#3543
(`integer - signed` operands swapped), both on the `numeric_std` path.

---

**Title:** synth: `std_logic_signed` `"="(std_logic_vector, integer)` sign-extends instead of converting the integer to the vector's length; synthesis ≠ simulation

## Description

With `ieee.std_logic_signed`, comparing a 4-bit vector with an integer
literal outside its signed range, e.g. `v = 15` with `v = "1111"`:

- **simulation** says true;
- **`ghdl --synth`** (and ghdl-yosys-plugin) says false.

Simulation follows the package source. `std_logic_signed."="(L:
STD_LOGIC_VECTOR; R: INTEGER)` returns `SIGNED(L) = R`, and
`std_logic_arith."="(L: SIGNED; R: INTEGER)` compares
`CONV_SIGNED(L, L'length)` with `CONV_SIGNED(R, L'length)`. The integer
is converted to the vector's length (4 bits: 15 → `"1111"`), so the
result is true.

Synthesis instead sign-extends the vector to 32 bits and compares it
with +15. That can never be true for a 4-bit vector. In-range values
(e.g. `v = 3`) agree.

Real-world impact: the hardh264 H.264 encoder (2008, Synopsys-style
VHDL) uses `zig = 15`, `zig = 11` etc. on a 4-bit counter to select
quantiser coefficients. The synthesised quantiser picks wrong scale
factors for 4 of 16 positions, while GHDL simulation is correct.

## Reproducer

`eq.vhd`:
```vhdl
library ieee;
use ieee.std_logic_1164.all;
use ieee.std_logic_arith.all;
use ieee.std_logic_signed.all;

entity eq is
  port (v   : in  std_logic_vector(3 downto 0);
        y15 : out std_logic;    -- v = 15
        y3  : out std_logic);   -- v = 3 (in range: control)
end eq;

architecture a of eq is
begin
  y15 <= '1' when v = 15 else '0';
  y3  <= '1' when v = 3  else '0';
end a;
```

`tb.vhd`:
```vhdl
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb is end tb;

architecture s of tb is
  signal v : std_logic_vector(3 downto 0) := "0000";
  signal y15, y3 : std_logic;
begin
  u: entity work.eq port map (v, y15, y3);
  process begin
    for i in 0 to 15 loop
      v <= std_logic_vector(to_unsigned(i, 4));
      wait for 1 ns;
      if y15 = '1' then report "v=" & integer'image(i) & ": v = 15 is true"; end if;
      if y3  = '1' then report "v=" & integer'image(i) & ": v = 3 is true"; end if;
    end loop;
    wait;
  end process;
end s;
```

`run.sh`:
```sh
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
```

## Expected

RTL simulation and the netlist simulation both report `v = 3` and
`v = 15`.

## Actual

```
== RTL simulation
tb.vhd:17:25:@4ns:(report note): v=3: v = 3 is true
tb.vhd:16:25:@16ns:(report note): v=15: v = 15 is true
== ghdl --synth netlist
  ...
  -- eq.vhd:14:21
  n3 <= std_logic_vector (resize (signed (wrap_v), 32));  --  sext
  -- eq.vhd:14:21
  n5 <= '1' when n3 = "00000000000000000000000000001111" else '0';
  ...
== netlist simulation
tb.vhd:17:25:@4ns:(report note): v=3: v = 3 is true
```

The netlist never reports `v = 15`.

A side note, in case it is unintended: the `--out=vhdl` netlist repeats
the design's `std_logic_arith`/`std_logic_signed` use clauses next to
its own `numeric_std` use, so it does not analyse as emitted (`no
declaration for "signed" (due to conflicts)`). `run.sh` deletes those
lines.

## Versions

- GHDL 6.1.0, built from source (tag `v6.1.0`, commit `4422d603`), mcode backend
- ghdl-yosys-plugin `c21051d6` (2026-11-02)
- Yosys 0.71+ (`b4c586fd3`)
- Debian 13, x86_64

## Workaround

Compare with bit-string literals of the vector's width (`v = x"F"`).
These mean the same in both.
