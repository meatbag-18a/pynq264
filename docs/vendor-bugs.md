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
Versions: hardh264 GitHub mirror `ce5e6c47` (= SourceForge CVS head),
GHDL 6.1.0, ghdl-yosys-plugin `c21051d6`, yosys 0.71 (see `pynq/README.md`).

| ID | Where | Severity | Status |
|---|---|---|---|
| HH-1 | hardh264 `h264cavlc`: run_before buffer overwritten | **Wrong output** (non-conformant blocks) | Open: fix in Phase 6b |
| HH-2 | hardh264 glue: chroma-DC / transform output collision | **Deadlock** | Open: fix in Phase 6b |
| HH-3 | hardh264: no chroma QP mapping | Wrong output at QP ≥ 30 | Open: fix in Phase 6b |
| HH-4 | hardh264 `h264topskeleton`: `align_VALID` never driven | Skeleton never finishes a slice | Worked around (`rtl/h264/h264_intra_core.v`) |
| HH-5 | hardh264 `tests/h264topsim`: ambiguous textio calls | Does not compile in GHDL | Worked around (`sim/hardh264/h264enc_tb.vhd`) |
| HH-6 | hardh264 `h264intra8x8cc`: `CMODEO` never assigned | Cosmetic (undriven output) | Worked around (header CMODE tied to DC) |
| GH-1 | GHDL synthesis: `std_logic_signed` `=` with an integer | **Synthesis ≠ simulation** | Worked around (fork commit `e5cfddd`) |
| GH-2 | ghdl-yosys-plugin: `-g` overrides persist | Import fails | Worked around (`rtl/h264/import_hardh264.sh`) |
| GH-3 | ghdl-yosys-plugin `ghdl -read` + Verilog instance | Crash | Worked around (per-entity import) |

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

**Fix direction.** Hold `READY` low until the buffer of the parity about
to be written has been released by the output side (after its run_before
completes), or add a third buffer. Then stress-test with randomised
blocks and gaps.

### HH-2: Deadlock: chroma DC transform and core transform collide

**Explanation.** The quantiser has one input, shared by `coretransform`
(4×4 AC/luma coefficients) and the chroma DC 2×2 transform
(`h264dctransform` with `TOGETHER=1`). The glue only lets the DC transform
start when `coretransform` is not valid in the *current* cycle
(`READYO <= intra4x4_CHREADY and not coretransform_valid`). Once started,
a `TOGETHER=1` transform emits its four values on four consecutive
cycles, ignoring `READYO`. If `coretransform` becomes valid during those
cycles, both drive the quantiser in the same cycle. The mux gives
`coretransform` priority and DC values are lost. The downstream counters
(dequantise, inverse DC, `h264buffer`) then expect data that never arrives,
`h264buffer` never signals `DONE`, and the encoder stops.

The collision only happens when the schedule is shifted by CAVLC
back-pressure, i.e. on busy blocks at low QP. That is high bitrates, the
operating point we want. **It also hits real footage:** Xiph
`crowd_run_1080p50` (every 2nd frame, 10 frames) hangs at QP 12
(~300 Mb/s); QP 16 (236 Mb/s) and above completes. The collision is observed directly; that it
causes the hang is the evident consequence, not yet traced signal by
signal.

**Test case.** Generate a 64×32 noisy frame:
`ffmpeg -f lavfi -i "testsrc2=size=64x32:rate=1,noise=alls=60:allf=t" -frames:v 1 -pix_fmt yuv420p -f rawvideo hh2.yuv`.
Encode it at QP 18. At CIF, the same noise fails at every QP ≤ 16.

**Expected.** The frame finishes and the stream is conformant.

**Observed.**
- GHDL behavioural model: assertion failure "two strobes clash"
  (`coretransform_valid` and `dctransform_VALID` both high) at 70 255 ns.
- Verilator model: no output byte or reconstruction for 200 000 CLK2
  cycles, and the watchdog stops the run.
- The same frame at QP 16 or 20 completes.

**Fix direction.** Never let a 4-cycle DC burst start unless the
quantiser input is reserved for 4 cycles: an explicit arbiter or
reservation for the shared quantiser port. Add an always-on
protocol checker and a bounded-liveness check (Phase 6b).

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

**Fix direction.** Map QPy to QPc (Table 8-15) for chroma blocks in
quantise, dequantise and the chroma DC paths.

### HH-4: `h264topskeleton` never finishes a slice

**Explanation.** The skeleton top level declares `align_VALID` (the pulse
that pushes the end-of-slice stop bit and alignment through `h264tobytes`)
but never assigns it. Nothing ends the NAL, so `tobytes_DONE` never
asserts. The simulation top `h264topsim` does drive it.

**Test case.** Search `src/h264topskeleton.vhd` for an assignment to
`align_VALID`.

**Expected.** The signal is driven, for example from a port, after
`xbuffer_DONE` at the end of a frame.

**Observed.** There is no assignment. Workaround: `rtl/h264/h264_intra_core.v`
has an `ALIGN_VALID` input.

### HH-5: `tests/h264topsim.vhd` does not compile in GHDL

**Explanation.** Calls such as `write(sout, "Framenum: ")` are ambiguous
in VHDL. The literal could be a `string` or a `bit_vector`, and
`std.textio` has both overloads. Older simulators accepted them; GHDL
(correctly) rejects them.

**Test case.** Run `ghdl -a --std=08 -frelaxed -fsynopsys misc.vhd h264components.vhd tests/h264topsim.vhd`.

**Expected.** The file analyses.

**Observed.** `can't resolve overload for procedure call`. Workaround:
`sim/hardh264/h264enc_tb.vhd` uses `string'("...")`.

### HH-6: `h264intra8x8cc` never assigns `CMODEO`

**Explanation.** The module only implements DC chroma prediction, and the
assignment of its `CMODEO` output is commented out. The port keeps its
declared default in simulation, but in synthesis it is undriven.
Harmless as long as nothing uses it: the header must be given mode 0 (DC)
directly.

**Test case.** Synthesise `h264intra8x8cc` with ghdl-yosys-plugin.

**Expected.** No undriven output ports.

**Observed.** `port "CMODEO" is never assigned`.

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
