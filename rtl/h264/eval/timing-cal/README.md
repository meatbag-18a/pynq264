# DSP48E1 timing for the xc7z020-1 chipdb

`xc7z020-1.dsp-only.cal.json` is a `--timing-cal` file for the fork's
`xilinx_gen.py`. It holds only the `dsp48e1` table, copied unchanged from
`himbaechel/uarch/xilinx/gen/timing-cal/xc7a50t-1.slow.cal.json` in the
nextpnr fork (`pynq/src/nextpnr`). That file was last changed in fork commit
b029124ee67d0c86596a902c6156aa1c8cf79bf9, and its sha256 is c48dfbc7…306ee.
The fork was at b3f3ee59928154c2d157c5801cdfa3b2d7c4ecc2 when the table was
copied.

Without a `dsp48e1` table the generator gives the DSP48E1 no timing arcs, so
nextpnr times no path through a DSP. With this file the generator adds:
- the A/B/C/PCIN/CARRYIN/CARRYCASCIN → P/PCOUT/CARRYOUT/CARRYCASCOUT arcs, for
  the multiplier and adder-only variants;
- with PREG=1, the setup and hold times against CLK, and CLK → P/PCOUT.

The file sets no other key, so routing, LUT, FF and BRAM timing stay as in the
plain X-Ray chipdb. The generator reads `classes`, `per_use`, `lut_pin`,
`lut_stage_overhead`, `clk_q`, `setup`, `hold`, `bram` and `site_zero` only
when they are present.

**These figures are estimates from the xc7a50t-1, not sign-off timing.** The
Zynq-7020 PL is Artix-7 class with the same -1 grade. Limits:
- Input, M and other pipeline registers (AREG, BREG, MREG, …) are not
  modelled. A cell that uses them still gets the unregistered arcs.
- The CE and RST pins have no arcs.

To build the chipdb, see `rtl/h264/eval/pnr.sh` and add
`--timing-cal rtl/h264/eval/timing-cal/xc7z020-1.dsp-only.cal.json`. The output
is `build/chipdb/chipdb-xc7z020clg400-1-dspcal.bin`.
