# Bugs found in vendored and toolchain code

Found during Phase 6 (hardh264 evaluation). For each bug: what is wrong
in plain terms, a minimal test, and expected versus observed behaviour.

All tests are in `sim/hardh264/bugs/repro.sh` (prints `BUG PRESENT` or
`ok` per case):
```bash
source pynq/env.sh
sim/hardh264/build.sh            # models of hardh264 (vendor/hardh264 submodule)
sim/hardh264/bugs/repro.sh       # all cases (~10 s); or e.g. repro.sh HH-1 GH-1
```
Versions: hardh264 GitHub mirror `ce5e6c47` (= SourceForge CVS head) when found;
All HH bugs are fixed (Phase 6b), so `repro.sh` now reports `ok` for them.
Toolchain:
GHDL 6.1.0, ghdl-yosys-plugin `c21051d6`, yosys 0.71 (see `pynq/README.md`).

| ID | Where | Severity | Status |
|---|---|---|---|
| HH-1 | hardh264 `h264cavlc`: run_before buffer overwritten | **Wrong output** (non-conformant blocks) | **Fixed** (fork: third buffer bank) |
| HH-2 | input feeder runs ahead of `NEWLINE`; stale chroma DC then collides | **Deadlock** | **Fixed** (feeders; `dctransform` reset at `NEWLINE`) |
| HH-3 | hardh264: no chroma QP mapping | Wrong output at QP ≥ 30 | **Fixed** (fork: `CHROMA` ports; glue tags) |
| HH-7 | hardh264 (de)quantise: no scale step for QP 48–51 | Wrong output at QP ≥ 48 | **Fixed** (fork) |
| HH-4 | hardh264 `h264topskeleton`: `align_VALID` never driven | Skeleton never finishes a slice | **Fixed** (fork: `ALIGN_VALID` input) |
| HH-5 | hardh264 `tests/h264topsim`: ambiguous textio calls | Does not compile in GHDL | **Fixed** (fork: `string'` qualifiers) |
| HH-6 | hardh264 `h264intra8x8cc`: `CMODEO` (and `XXC`) never assigned | Undriven outputs | **Fixed** (fork) |
| HH-8 | hardh264 `h264dctransform`: input and output share one counter and one register set; `READYI` 2 cycles late | Stray burst / overwritten 2x2 if input overlaps output (HH-2 mechanism) | **Fixed** (fork: separate counters and registers, overrun assertion) |
| GH-1 | GHDL synthesis: `std_logic_signed` `=` with an integer | **Synthesis ≠ simulation** | Worked around (fork commit `e5cfddd`); [report](bug-reports/GH-1-ghdl-synth-signed-eq.md) |
| GH-2 | ghdl-yosys-plugin: `-g` overrides persist | Import fails, or **silently wrong generic** | Worked around (`rtl/h264/import_hardh264.sh`); [report](bug-reports/GH-2-plugin-generic-override-persists.md) |
| GH-3 | ghdl-yosys-plugin `ghdl -read` + Verilog instance | Crash | Worked around (per-entity import); [report](bug-reports/GH-3-plugin-read-generics-crash.md) |

---

## hardh264

### HH-1: CAVLC run_before data overwritten by a later block

**Explanation.** `h264cavlc` reads each 4×4 block's coefficients into
`coeffarray`/`runbarray`. These are double-buffered: a parity bit flips
for every block read in. The output side then codes the block, and its
run_before sub-processor walks `runbarray` one run per CLK. Runs longer
than 7 take one extra CLK per extra zero. The input side accepts a new
block whenever it is not already reading one (`READY <= not eenable`). It
never checks that the buffer it is about to fill is free. So block N+2,
which uses the same parity as block N, can overwrite block N's runs while
block N's run_before is still being coded. That happens when block N has
a long run and is followed by two short blocks, e.g. the two 4-coefficient
chroma-DC blocks that follow luma block 15 of every macroblock.

The coded run is wrong but has the same length, so a decoder does not
lose sync: it silently puts a coefficient in the wrong position. The
encoder's own reconstruction used the right position, so encoder and
decoder disagree for that 4×4 block, and intra prediction spreads the
error into the blocks below and to the right.

**Test case.**
1. Unit level (`sim/hardh264/bugs/cavlc_unit_tb.vhd`). Feed three blocks
   to `h264cavlc` two CLK2 apart (reverse zigzag order, as the encoder
   does):
   - block 1: `-1 0 0 0 0 0 0 0 0 0 0 0 0 -1 0 -1`, i.e. ±1 at zigzag
     positions 0, 2 and 15 (total_zeros 13, runs 12 then 1);
   - block 2: `1 21 -7 -47` (chroma DC);
   - block 3: `7 68 -57 -116` (chroma DC).
2. Whole encoder. Take a 64×64 crop at (1568, 720) of ffmpeg's `testsrc2`
   at 1920×1080, frame 0, and encode it at QP 20. The full 1080p frame
   fails the same way at macroblock (row 46, col 100), luma block 15.

**Expected.** Block 1's run_before code word is `000000001` (run 12 with
zerosLeft 13) followed by `0` (run 1 with zerosLeft 1): `0000000010`. The
decoder output with the loop filter off equals the encoder reconstruction.

**Observed.** Back to back, block 1's run_before is `0000000011`. The last
run is coded as 0, because block 3 overwrote it. Block 1 alone, or with a
gap of ≥ 5 CLK2 before block 3, gives `0000000010`. In the crop, 77 luma
pixels differ between decoder and encoder (maximum difference 4). ffmpeg
reports no error.

**Fix (Phase 6b, fork `src/h264cavlc.vhd`).** Up to three blocks are in
flight (output stage, holding stage, block being read in), so the arrays
now have three banks, used in rotation 0, 1, 2. The block being read in
can never share a bank with the block being output. Handshake timing is
unchanged: streams are byte-identical except for the corrected run
codes, and cycle counts are identical (checked against the pre-fix model
on 1080p content and on the crop; the crop changes in exactly one byte).

**Tests.** `repro.sh HH-1` reports ok. `sim/hardh264/cocotb/run.py cavlc` checks
`h264cavlc` bit-exactly against an independent Python CAVLC model
(`cavlc_model.py`, from the standard's tables). Its tests:
- the HH-1 block sequence;
- 3,000 widely spaced blocks (these validate the model against the RTL);
- randomised blocks (16/15/4 coefficients, long runs, escapes, trailing
  ones, random nC) back to back and with random gaps.

The random test finds HH-1 on the unfixed RTL. The fixed RTL passes 3
seeds × 150,000 blocks.

### HH-2: Deadlock: the input feeder runs ahead of `NEWLINE`; a stale chroma DC then collides

**Explanation (revised in Phase 6b).** Phase 6 saw the chroma DC burst
(`h264dctransform` with `TOGETHER=1`) and `coretransform` drive the shared
quantiser input in the same cycle, and blamed the glue's check
(`READYO <= CHREADY and not coretransform_valid`). Tracing the GHDL model
showed that this is a symptom. The cause:

1. Both simulation feeders (ours were adapted from upstream
   `tests/h264topsim.vhd`) feed the next MB row's chroma as soon as
   `intra8x8cc.READYI` allows. Luma waits for `XBUFFER_DONE` and
   `NEWLINE` at the end of a row; chroma does not. `h264intra8x8cc`
   requires `NEWLINE` before the first `STROBEI` of a row. Also,
   `STROBEI` has priority over `NEWLINE` in both intra modules, so
   strobes during `NEWLINE` are wiped by the next idle cycle.
2. Depending on timing (CAVLC back-pressure, hence content and QP),
   `intra8x8cc` starts that MB's Cb and sends its four DC sums to
   `dctransform`. That DC then waits for `CHREADY`, which never comes,
   because luma has finished the row.
3. `NEWLINE` resets `intra8x8cc` but not `dctransform`, whose `RESET` is
   `NEWSLICE` only. The stale 2x2 stays. When the re-fed MB sends its DC
   sums, `dctransform`'s single counter `ixx` (shared by input and
   output) moves off 0. With `TOGETHER=1` that starts an output burst with
   no `READYO`, so it collides with `coretransform`. Values are lost, the
   counters downstream lose sync, and `h264buffer` never signals `DONE`.

**Test case.** Generate a 64×32 noisy frame:
`ffmpeg -f lavfi -i "testsrc2=size=64x32:rate=1,noise=alls=60:allf=t" -frames:v 1 -pix_fmt yuv420p -f rawvideo hh2.yuv`.
Encode it at QP 18. At CIF, the same noise failed at every QP ≤ 16. On real
footage, Phase 6 saw hangs on Xiph `crowd_run` at QP 12 and on Minecraft
at QP 12 and 16.

**Expected.** The frame finishes and the stream is conformant.

**Observed (before the fix).**
- GHDL behavioural model: assertion failure "two strobes clash:
  coretransform_valid and dctransform_VALID" at 70 255 ns. The trace:
  - DC loaded at 56 115 ns for the next row's first MB;
  - no `CHREADY` after that;
  - `NEWLINE` at 69 785 ns;
  - a stray burst at 70 245 ns with `READYO = 0`.
- Verilator model: no output byte or reconstruction for 200 000 CLK2
  cycles, and the watchdog stops the run.

**Fix (Phase 6b).**
- Both feeders (`sim/hardh264/h264enc_tb.vhd`,
  `sim/hardh264/verilator/tb.cpp`) feed chroma of MB row r only after
  luma has opened row r: its first strobe after `NEWLINE`, never while
  `NEWLINE` is high. Phase 7's real feeder must follow the same rule.
- Hardening: `dctransform` is also reset by `NEWLINE`
  (`rtl/h264/h264_intra_core.v`, and the GHDL testbench). The pipeline is
  drained at `NEWLINE`, so this only discards a stale 2x2.
- An earlier attempt (a reservation of the quantiser input) did not
  help, because the stray burst bypasses `READYO`. It was dropped.

**Tests.** `repro.sh HH-2` reports ok, and the GHDL model runs it without
assertions; its stream and reconstruction equal the Verilator model's.
CIF `testsrc2` with `noise=alls=20` and `alls=60`, 2 frames, QP 0–51: all
finish and are conformant. 1080p corpus (the Phase 6 set: 8 clips,
QP 12–28): 40/40 finish and are conformant, including the former hangs
(crowd_run QP 12, Minecraft QP 12 and 16, noise QP 12).

### HH-3: Chroma uses the luma QP (wrong at QP ≥ 30)

**Explanation.** One `QP` drives quantise and dequantise for both luma and
chroma. H.264 derives the chroma QP (QPc) from QPy through a table that
is the identity only below 30 (and only with `chroma_qp_index_offset = 0`).
At QPy ≥ 30, the decoder dequantises chroma with QPc < QPy, but the encoder
reconstructed with QPy. The upstream comments mention this limitation.

**Test case.** Take frame 0 of `testsrc2` at 352×288 and encode it at QP 29
and at QP 30.

**Expected.** Both are conformant (decoder output with the loop filter off
equals the encoder reconstruction).

**Observed.** QP 29 is conformant. At QP 30 the chroma planes differ. QP
32, 36 and 40 fail as well.

**Fix (Phase 6b).**
- On the fork, `h264quantise` and `h264dequantise` have a new input
  `CHROMA` (default `'0'`, so the upstream skeleton is unchanged).
  `DCCI` implies chroma.
- They use QPc = Table 8-15(QPy), with `chroma_qp_index_offset = 0`, for
  chroma samples. The QP travels down the pipeline with each sample (the
  scale step reads it two stages after the table lookup).
- `h264quantise` passes the flag on as `CHROMAO`, for the dequantiser.
- The glue tags each `coretransform` block luma or chroma at its first
  input row, using a small tag FIFO, and applies the tag to its 16 output
  coefficients.
- QP < 30 is unaffected.

**Tests.** `repro.sh HH-3` reports ok. QP 0–51 on CIF `testsrc2` and
noisy `testsrc2` are conformant.

### HH-7: (De)quantiser has no scale step for QP 48–51

**Explanation.** The final scale step in `h264quantise` and
`h264dequantise` selects the shift by QP/6 through an `if … elsif` chain
whose last branch is "QP ≥ 42". QP 48–51 (QP/6 = 8) therefore get the
QP/6 = 7 shift. On the dequantiser side, luma reconstruction is then
half the decoder's. (Chroma never reaches it: QPc ≤ 39.)

**Test case.** Encode frame 0 of `testsrc2` at 352×288 at QP 47, 48 and 51.

**Expected.** All conformant.

**Observed.** QP 47 is conformant. At QP 48–51 almost every luma pixel
differs; chroma is fine.

**Fix (fork).** Add the "< 48" branch and a QP 48–51 branch, shifting one
more bit, in both modules. `repro.sh HH-7` reports ok.

### HH-4: `h264topskeleton` never finishes a slice

**Explanation.** The skeleton top level declares `align_VALID` (the pulse
that pushes the end-of-slice stop bit and alignment through `h264tobytes`)
but never assigns it. Nothing ends the NAL, so `tobytes_DONE` never
asserts. The simulation top `h264topsim` does drive it.

**Test case.** Search `src/h264topskeleton.vhd` for an assignment to
`align_VALID`.

**Expected.** The signal is driven, for example from a port, after
`xbuffer_DONE` at the end of a frame.

**Observed.** There is no assignment. (Our glue,
`rtl/h264/h264_intra_core.v`, has always had an `ALIGN_VALID` input.)

**Fix (fork).** `ALIGN_VALID` is now an input port of the skeleton, to be
pulsed after `xbuffer_DONE` at the end of a slice. `repro.sh HH-4` drives
the skeleton with `sim/hardh264/bugs/skeleton_tb.vhd` (64×64 noise, QP 24)
and checks that it finishes the slice with a NAL identical to the model.
A CIF frame at QP 28, 36 and 51 also matches.

The skeleton and `h264topsim` were also brought up to date with the other
fixes (fork commits, one per bug):
- header `CMODE` from `CMODEO` (HH-6);
- chroma tagging for QPc (HH-3);
- `dctransform` reset at `NEWLINE`, plus the feeding rule. `h264topsim`'s
  own feeder had the HH-2 bug: CIF noise at QP 4 lost sync before and is
  conformant after.

### HH-5: `tests/h264topsim.vhd` does not compile in GHDL

**Explanation.** Calls such as `write(sout, "Framenum: ")` are ambiguous
in VHDL. The literal could be a `string` or a `bit_vector`, and
`std.textio` has both overloads. Older simulators accepted them; GHDL
(correctly) rejects them.

**Test case.** Run `ghdl -a --std=08 -frelaxed -fsynopsys misc.vhd h264components.vhd tests/h264topsim.vhd`.

**Expected.** The file analyses.

**Observed.** `can't resolve overload for procedure call`.

**Fix (fork).** All 80 literals are written as `string'("...")`.
`h264topsim` now analyses and runs. On a CIF frame at QP 28, and at QP 36
from a copy with that constant changed, its slice and reconstruction
equal the model's, and ffmpeg decodes its `test.264`.

### HH-6: `h264intra8x8cc` never assigns `CMODEO`

**Explanation.** The module only implements DC chroma prediction, and the
assignment of its `CMODEO` output is commented out. The port keeps its
declared default in simulation, but in synthesis it is undriven.
Harmless as long as nothing uses it: the header must be given mode 0 (DC)
directly.

**Test case.** Synthesise `h264intra8x8cc` with ghdl-yosys-plugin.

**Expected.** No undriven output ports.

**Observed.** `port "CMODEO" is never assigned` (also `port "XXC" is
never assigned`).

**Fix (fork).** `CMODEO <= "00"` (DC, the only mode this module predicts).
`XXC <= '0'`: nothing uses it, and `XXO` (`crcb & quad`) never carries
into the macroblock X. The glue now takes the header's `CMODE` from
`CMODEO`. `repro.sh HH-6` reports ok, and the build no longer warns.

### HH-8: `h264dctransform` shares its counter and registers between input and output

**Explanation.** The 2x2 DC transform (used forward with `TOGETHER=1`
for chroma DC, and inverse) uses one counter `ixx` and one register set
for both the input and the output side:

- a 2x2 that starts arriving while the previous one is still held (or
  being output) overwrites it;
- it also moves the counter off 0, and with `TOGETHER=1` an output burst
  then starts without `READYO` ("two strobes clash" in HH-2);
- `READYI` (`not iout`) is two cycles late, because inputs are
  registered (`enablei`) before use. A producer that waits for `READYI`
  can still overlap.

The encoder's sequencing normally avoids the overlap, which is why it
only showed up through the HH-2 feeder problem.

**Test case.** `sim/hardh264/cocotb/run.py dctransform0 dctransform1`:
random 2x2s with random gaps and random `READYO`, a second 2x2 completing
while the first waits, and `RESET` recovery. Each test checks the outputs
against the Hadamard model and checks the burst and `READYO` rules.

**Observed (upstream).** All three tests fail for both `TOGETHER` values:
- lost values (e.g. 10,451 of 16,000);
- outputs without `READYO`, and broken `TOGETHER` bursts;
- `READYI` stays 0 although there is room.

**Fix (fork).**
- Separate input and output counters (`ixx`, `oxx`) and output
  registers.
- A completed 2x2 goes straight to the output registers when they are
  free. This keeps upstream timing: encoder streams, reconstruction and
  cycle counts are identical, as checked on CIF noise at QP 0–51
  (104 encodes).
- Otherwise the 2x2 is held in the input registers (`READYI = 0`) until
  the output side is free.
- `READYI` also accounts for a 2x2 still on its way in.
- A third 2x2 arriving while one is held fails the assertion
  "h264dctransform: input overrun" in simulation.

Cost: four 16-bit registers and a few flip-flops. Both `TOGETHER`
benches pass. The GHDL encoder model runs without the assertion firing.

---

## Toolchain (GHDL / ghdl-yosys-plugin)

### GH-1: GHDL synthesis and simulation disagree on `std_logic_signed` "=" with an integer

**Explanation.** With `ieee.std_logic_signed`, the code compares a 4-bit
vector with an integer literal larger than the vector's signed range,
e.g. `zig = 15` where `zig = "1111"`:
- GHDL **simulation** says true (the vector's bits equal the integer's
  low bits). This is the behaviour hardh264 relies on, and its RTL is
  conformant under it.
- GHDL **synthesis** (`ghdl --synth` and ghdl-yosys-plugin) sign-extends
  `zig` to 32 bits (-1) and compares it with +15: false.

In `h264quantise` and `h264dequantise`, the synthesised quantiser
therefore uses the wrong scaling factors for 4 of the 16 coefficient
positions (`zig` = 10, 11, 12, 15). The synthesised encoder's
reconstruction then no longer matches a standard decoder.

**Test case.** `sim/hardh264/bugs/ghdl_signed_eq.vhd`: outputs
`zig = 15`, `zig = 11` and `zig = 3` for a 4-bit `zig`, driven through all
16 values by `ghdl_signed_eq_tb.vhd`. Run it as RTL and as the netlist
from `ghdl --synth --out=vhdl`.

**Expected.** RTL and netlist match the same three values (3, 11 and 15).

**Observed.** RTL matches 3, 11 and 15. The netlist matches only 3: the
emitted VHDL compares `resize(signed(zig), 32)` with
`"…00001111"`.

**Workaround.** Commit `e5cfddd` on the fork
(https://github.com/meatbag-18a/hardh264) compares with bit-string literals (`zig = x"F"`), which mean the same in
both. Simulation output is unchanged (bit-identical). Worth reporting to
GHDL with this test case.

### GH-2: ghdl-yosys-plugin keeps `-g` generic overrides between commands

**Explanation.** In one yosys session, a `ghdl -gNAME=VAL … -e A` command
leaves the override active for later `ghdl` commands. A later entity
without that generic then fails to elaborate.

**Test case.** In one yosys session:
- `ghdl --std=08 -frelaxed -fsynopsys -gTOGETHER=1 misc.vhd h264dctransform.vhd h264quantise.vhd -e h264dctransform`
- then `ghdl --std=08 -frelaxed -fsynopsys h264quantise`

**Expected.** Both entities are imported. The override applies to
`h264dctransform` only.

**Observed.** `error: no generic "together" for -g` on the second command.
Workaround: one yosys process per entity, written to RTLIL
(`rtl/h264/import_hardh264.sh`).

### GH-3: `ghdl -read` crashes when Verilog instantiates entities with generics

**Explanation.** `ghdl -read` loads VHDL so that Verilog modules can
instantiate it (mixed-language designs). libghdl crashes during
`hierarchy` when a Verilog module instantiates a VHDL entity that has
generics.

**Test case.** Run `ghdl -read --std=08 -frelaxed -fsynopsys misc.vhd h264dctransform.vhd h264quantise.vhd`,
then `read_verilog` and `hierarchy -top`, with either:
- (a) `sim/hardh264/bugs/ghdl_read_wrap.v`: `h264dctransform #(.TOGETHER(1))`
  plus a plain `h264quantise`; or
- (b) `ghdl_read_default.v`: `h264dctransform` without a parameter override.

**Expected.** The hierarchy elaborates. (A single generic-free entity,
or `h264dctransform` alone with the override, does work.)

**Observed.**
- (a) `raised STORAGE_ERROR : stack overflow or erroneous memory access`.
- (b) `raised CONSTRAINT_ERROR : libghdl_synth.adb:368 index check failed`.

Workaround: per-entity elaboration (GH-2 workaround).
