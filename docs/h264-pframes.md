# Mode A core, Track P (Phase 6b step 7): P-frame design sketch

Status: **sketch, 2026-12-11; Track P phase 1 built** (standalone blocks
and benches, see "As built: Track P phase 1"; phase 2 = integration,
planned below). Refines [h264-core.md](h264-core.md)
(approved; §8 decisions D1–D12 stand) for step 7 of
[phases/06b-hardh264-extensions.md](phases/06b-hardh264-extensions.md)
(design decision 4: ME). Nothing here reopens a decision there. Models
(first stab, only their own small self-tests have run):
`sim/h264/models/mvpred.py`, `me.py`, `refstore.py`. Interface stubs (no
logic, not instantiated): `rtl/h264/p/p_mvpred.v`, `rtl/h264/p/p_refwin.v`.

Track P starts once the intra core (R4) is integrated. What is fixed
already:
- one reference (`num_ref_frames = 1`, refIdx always 0);
- one slice per picture;
- deblocking off, so the decoder's reference equals our reconstruction;
- P_Skip is decided in S3 (CBP = 0 and MV == skip MV), with S1 supplying
  mvd and `rec_skip` to `h264_mbwriter.v`;
- no S2 bypass for skip MBs (D12);
- S1 budget of about 168 cycles/MB with even MVs and 8 refinement points.

## P1. Reference store

### Interface
The §4.2 channels are unchanged: read and write, one 384-B tile per
transaction, `len = 47`, ≤ 4 outstanding reads, data returned in order, no
fixed latency.

Users:
- **Write (S2 → store).**
  - The reconstructed MB goes through a 4 KB FIFO (≥ 10 MBs) to
    `rec_base + 384·n`, in beat order: luma rows 0–15 (2 beats per row),
    then Cb 8 beats, then Cr 8 beats. Sample *x* is at bits 8*x*+7:8*x* of
    the beat, as on `pix_data`.
  - Every picture writes, because every picture is a reference. The only
    exception: with an IDR interval of 1 the writes can be skipped.
  - All writes are acknowledged before `done`.
- **Read (refill → window cache).** P pictures only.

### Window cache

Organisation (spec §2): three MB-row slots, with reference MB row *r′* in
slot *r′* mod 3.

| Window | Banks | Depth | BRAM36 | One read gives |
|---|---|---|---|---|
| Luma | 4 row banks (line mod 4) × 3 column banks (8-px word mod 3), 64 bit | 12 lines × ⌈2·mbw/3⌉ words (1080p: 960) | 24 | any 4 lines × 24 px from 12 distinct banks; then aligned to 16 px |
| Chroma (D6) | 2 components × 2 column banks (word mod 2) | 24 lines × ⌈mbw/2⌉ words (1080p: 1,440) | 12 | 8 px of one line at any offset (two words); later 9 px, enough for bilinear |

`refstore.luma_bank` and `refstore.chroma_bank` define the mapping, and
the self-test checks that the luma reads never conflict. Following D9,
the BRAM outputs and the aligner are registered, so reads have a fixed
latency and carry a tag (the same scheme as `s1_sad64`).

### Access window and refill schedule

**Access window.** With an MV range of ±32 × ±16, MB (*c*, *r*) reads
tiles with |Δc| ≤ 2 and |Δr| ≤ 1. That gives:
- `first_user(c′, r′)` = (max(*c′*−2, 0), max(*r′*−1, 0));
- `last_user(c′, r′)` = (min(*c′*+2, mbw−1), min(*r′*+1, mbh−1)).

**Refill order** (`refstore.refill_order`):
1. MB rows 0 and 1, column-interleaved: (0,0), (0,1), (1,0), (1,1), …
   Both rows are needed from MB (0, 0) on, so this replaces a 120-tile
   preload with the spec's 6-tile frame-start prefetch.
2. Then rows 2 … mbh−1 in raster order.

**Flow-control rules.** `first_user` never decreases along this order, so
one pointer is enough.
- Tile (*c′*, *r′* ≥ 3) overwrites (*c′*, *r′*−3). It may be requested
  only once S1 has finished `last_user(c′, r′−3)`, which is an MB of row
  *r′*−2.
- S1 may start MB *n* (`win_ok`) once every tile with `first_user ≤ n`
  has arrived; valid bits are set as data lands.
- The refill runs up to 4 tiles ahead. In steady state that is one tile
  per coded MB, about 115 MBs of slack at 1080p.
- For tiny pictures (benches) the rule degenerates to a short stall at
  each row start, which is correct, just slower.
- `refstore.check_schedule` proves that S1 can never wait forever, for
  sizes 1×1 … 6×4 and 120×68.

**Frames.** A picture starts only after the previous one is `done` (spec
§4.4), so there is no read-after-write hazard between the recon write of
frame *f* and the refill of frame *f*+1. Overlapping frames would need a
per-tile check that the write has committed; that is not planned.

### Picture boundaries
- MB rows −1 and *mbh* (68 at 1080p) do not exist. The search area (P3)
  keeps every v1 read inside the picture, so the cache needs neither
  padding nor clamping.
- The picture is the **coded** 1920 × 1088. The 8 padding lines of MB row
  67 are valid reference data, because the decoder uses them too.
- **Edge clamping (later option, not v1; a choice of this sketch, not of
  the spec: v1 does not search out-of-picture MVs).** 8.4.2.2.1/8.4.2.2.2 clip reference coordinates to
  the picture. The aligner would do this as follows:
  - clamp each of the 4 line indices;
  - replicated lines all map to line 0 or line H−1, so the distinct lines
    still come from distinct row banks, and a 4:4 lane mux duplicates
    them;
  - clamp the word address, then use a per-pixel replicate mux on the
    left and right edges.

  This costs one more mux level in the aligner. The model already has it
  (`WindowCache.luma/chroma(clamp=True)`; `me.chroma_pred` and `recon.py`
  clamp).

### DDR address map (proposal; Phase 7 fixes `base`)
The core only sees `ref_base`/`rec_base`, and the feeder the input
buffer.

| Buffer | Offset | Size |
|---|---|---|
| REF0 | base | 3,133,440 B (8,160 × 384 = 765 × 4 KB) |
| REF1 | + 1 frame | same |
| IN0, IN1 (D8 input, ≥ 2 buffers per Phase 7) | + 2, + 3 frames | same each |

- About 12.5 MB in all, 4 KB aligned, so no 64-B AXI burst crosses
  4 KB.
- Ping-pong: picture *f* writes REF[*f* mod 2] and reads
  REF[(*f*+1) mod 2] (`AddrMap.bases`). The PS swaps after every picture.
- Suggested `base` = 0x1000_0000: clear of pump at 0x0400_0000. The NAL
  rings are Phase 5/7's.

### Memory model for simulation
`refstore.Memory` and `refstore.MemModel` are the reference behaviour.
Benches copy it: cocotb drivers directly, Verilator `tb.cpp` in C++.
- Random latency (default 10–60 cycles), ≤ 4 outstanding reads, in-order
  data.
- Random gaps on `rd_valid`, `wr_ready` and request ready.
- **Poison**: reading a tile never written in this run is an error. That
  catches reads of a reference that wasn't produced, and ping-pong
  mix-ups.
- A Phase-7-realistic mode (6 AXI bursts of 8 beats per tile) is
  optional.

## P2. MV predictor and P_Skip MV

### Rules (`mvpred.py`)
Only one partition shape exists (16×16, mbPartIdx 0, refIdxL0 = 0).
- **8.4.1.3.2 (neighbours).**
  - A = left MB, B = top, C = top-right, D = top-left (6.4.11.7 for a
    16×16 partition).
  - If C is not available, D replaces it.
  - A neighbour that is unavailable or intra gets mv (0, 0) and refIdx −1.
  - With one slice, "available" means inside the picture and already
    decoded. For 16×16 in raster order, C inside the picture is always
    decoded.
- **8.4.1.3.1 (median).**
  - If B and C (after the substitution) are both unavailable and A is
    available, then B = C = A (mv and refIdx).
  - Then, if exactly one of refIdxA/B/C is 0, mvp is that neighbour's MV.
  - Otherwise mvp is the component-wise median.
  - The directional special cases (8.4.1.3, 16×8/8×16) never apply.
- **8.4.1.1 (P_Skip).**
  - The skip MV is (0, 0) if A or B is unavailable (MB availability: an
    intra A/B is available), or if refIdxA = 0 with mvA = (0, 0), or
    refIdxB = 0 with mvB = (0, 0).
  - Otherwise it is the mvp above.

### What `bitstream.py` already has
`Picture.mvp`/`skip_mv` implement exactly these rules, quarter-pel, with
availability from the picture geometry plus "already decoded".
- R1 checked them pixel-exactly against ffmpeg: `check_streams.py`, 20
  random multi-frame streams with P_16x16 (MVs up to ±40 pel, including
  out-of-picture), P_Skip runs and intra-in-P, every frame equal to
  `recon.py`.
- Per-rule coverage was not counted.
- `mvpred.py` is standalone, and its self-test checks it against
  `bitstream.Picture` on 300 random pictures (1×1 … 5×4 MBs) with every
  rule branch hit. `bitstream.py` is **unchanged**.

### Neighbour context in hardware (`MvContext`, `p_mvpred.v`)
- refIdx is 0 for every inter MB (P_16x16 and P_Skip alike) and −1 for
  intra, so a context entry is {inter, mvx, mvy}. Availability comes from
  the MB counters.
- **A** is in registers: MB *n*−1's final S1 decision. S1 is MB-serial,
  so it is known before MB *n* starts.
- **B, C, D** come from S1's own 1-row store (mbw × ~20 bit, LUT-RAM or
  part of the context-store BRAM) through a 3-entry shift register:
  - at MB *c*, read entry *c*+1 (C), then shift D ← B ← C;
  - at row start, read B directly, and D is unavailable;
  - entry *c* is overwritten with MB *c*'s result at its end, so D must
    be held in a register, not re-read.
- S3 never needs MVs (S1 sends mvd), and `h264_mbwriter.v` keeps its own
  nC/mode store.
- Whether an MB is finally coded as skip (S3, after CBP) does not matter
  here: prediction only sees MV/refIdx. So there is no feedback from S3.

### Test plan
1. Done: model ≡ `bitstream.Picture` (self-test). R1's ffmpeg checks
   cover `bitstream.Picture`.
2. Done (`check_pframes.py --group rules`, see P5 "First model runs"):
   hand-built streams that target each rule, using `mvpred` rule
   coverage:
   - C→D in the right column;
   - B = C = A on MB row 0;
   - intra A/B/C;
   - each skip-zero clause;
   - the single-match cases;
   - median with no match.

   Built with `bitstream.py` + `recon.py`; ffmpeg output must equal the
   recon pixel for pixel (the `check_streams.py` pattern).
3. RTL: a cocotb bench of `p_mvpred` against `mvpred.MvContext` +
   `mvp16`/`skip_mv`: random inter/intra/MV sequences, `mb_width` 1–8,
   every rule hit.

## P3. Motion estimation (`me.py`)

Per MB of a P picture, in integer pel (bitstream MVs are 4×).

1. **Search area**: the MV range ±32 × ±16 intersected with "reference
   block inside the picture" (spec §1). Every bound is even.
2. **Candidates**, in order:
   - skip MV, mvp, zero, A, B, C, co-located;
   - an intra or unavailable neighbour, or an intra co-located MB, gives
     no candidate;
   - in even-MV mode, each is rounded toward zero to even;
   - each is **clipped** into the search area (a clipped MV is still a
     useful start), then de-duplicated keeping the first occurrence;
   - at most 6 distinct candidates, because the skip MV is zero or mvp.
3. **Cost** = 16·SAD + λ·bits.
   - λ = `intra.LAMBDA16[QP]`, the Q4 √(0.85·2^((QP−12)/3)), as for intra.
   - bits = 1 if MV == skip MV (a likely skip: one mb_skip_run bit).
   - Otherwise bits = 1 (mb_type ue(0)) + se(v) lengths of both
     quarter-pel mvd components (a 1-pel change costs se(4) = 7 bits).
   - SAD is 16×16 luma, source against reference.
   - A strictly lower cost replaces the best, so the first evaluated wins
     ties.
4. **Refinement** around the best candidate (refinement points outside
   the area are dropped, not clipped):

   | Mode | Points | Phase |
   |---|---|---|
   | even MVs (`me_ref_pts = 8`) | the step-2 ring: dx, dy ∈ {−2, 0, 2} without the centre | 1 |
   | odd MVs, `16` | step-2 ring, then step-1 ring around the new best (8 + 8) | 2 |
   | odd MVs, `24` | full ±2 square, one pass | 2, 30p only (232 cycles, spec §3.8) |

5. **Co-located MVs**: `ColMvStore`, one entry per MB address,
   {inter, mv}.
   - Single buffer: MB *n* reads entry *n* (previous picture) at S1 start
     and writes its own result at the end. No later MB reads *n*.
   - I pictures write "intra" everywhere, so after an I picture there is
     no co-located candidate.
   - Size 8,160 × 16 bit = 4 BRAM36 (8K × 4 each). Fallback if BRAM runs
     short: a 16 KB array in DDR read per MB row (240 B) on the reference
     read channel.

**SAD-unit schedule and cycles/MB** (spec §3.3; each candidate takes
4 cycles of `s1_sad64`, plus a pipeline drain of about 6 per dependent
phase):

| S1 phase | 8 points (even) | 16 points (odd) | 24 points (odd) |
|---|---:|---:|---:|
| candidates (≤ 6) | 6·4 + 6 = 30 | 30 | 30 |
| refinement | 8·4 + 6 = 38 | 2 × 38 = 76 | 24·4 + 6 = 102 |
| intra costs (`s1_intra`) | 70 | 70 | 70 |
| decision | 4 | 4 | 4 |
| MC fetch (luma 4 + chroma 16 + latency) | 26 | 26 | 26 |
| **total** | **168** | 206 | 232 |
| … with intra issues in the drain gaps | ~156 | ~194 | ~220 |

- With 8 points and even MVs, the spec's 168 fits 1080p60 (204).
- The 16-point mode fits 60p only with the overlap. The mvp computation
  (a few cycles) overlaps the 16-cycle current-MB load.
- The SAD unit is shared by time slots in a fixed order: ME candidates,
  then intra generators in the drain, then refinement. That is a single
  requester (the S1 sequencer), so no arbiter is needed, consistent with
  `s1_sad64`'s tag scheme.

## P4. Mode decision and MC

**Decision** (`decide_p_mb`):
1. **Forced skip.** If the skip MV is in the search area and
   SAD(skip) ≤ `SKIP_SAD_THR[QP]` (mean |residual| ≤ Qstep/6; tuned
   2026-12-11, decision 4 below), choose P16 with the skip MV.
2. Otherwise **intra** if `intra_cost_P < cost_P`, strictly. Here
   `intra_cost_P` is `s1_intra`'s chosen I4x4/I16 cost (unchanged
   module, unchanged decision) plus the extra mb_type bits in a P slice:
   - I_NxN: ue(5) − ue(0) = +4 bits;
   - I_16x16: ue(6+m) − ue(1+m).
3. Otherwise **P16** with the best ME MV.

The comparison uses luma only. Chroma costs are not compared (intra's
chroma mode is chosen separately, as in I pictures).

**Output.**
- MB record: kind = 2 (P_L0_16x16), mvd = mv − mvp, and
  `rec_skip` = (mv == skip MV), as `h264_mbwriter.v` expects. A forced
  skip that ends up with CBP ≠ 0 is coded as P16 with that mvd, which is
  harmless.
- S1's MV context entry and co-located entry are written for every MB:
  inter with mv, or intra.
- `s1_intra` must also **export its chosen cost** (today it outputs only
  kind and modes). This is the one change to R3's module.

**SAD sharing.** The intra cost generators and ME both feed `s1_sad64`
(`in_b` comes from the intra generator or from the window aligner). The
intra path runs for every MB of a P picture, as in the budget.

**MC fetch** (after the decision):
- Luma: 4 aligned reads of 4 × 16 px into the prediction buffer.
- Chroma, even MVs: an integer chroma MV (mv/2), 8 lines × 8 px per
  component, a plain copy.
- Intra MBs leave the prediction-buffer slot unused, because S2 predicts
  intra itself.

**S2 for P16** (`me.encode_p_mb_s2`): prediction from the buffer, 16
luma 4×4 blocks plus chroma DC/AC, **inter rounding** (xform `inter=True`,
f = 1/6), with no I16 DC path. The recon goes to the reference store and
the context store as for intra.

**Phase 2: odd integer MVs** (8.4.2.2.2, ChromaArrayType 1).
- The chroma MV is the luma MV in 1/8 chroma pel, so an odd integer luma
  MV gives xFracC/yFracC = 4.
- predC = ((8−xF)(8−yF)·A + xF(8−yF)·B + (8−xF)yF·C + xF·yF·D + 32) >> 6
  over a 9 × 9 window: 2 words per line from the chroma banks, plus one
  extra line (18 cycles per component pair instead of 16).
- The ME is unchanged apart from dropping the even rounding and using 16
  or 24 refinement points. `recon.py` and `me.chroma_pred` already
  implement the general formula, and the self-test checks it in odd mode.
- Half/quarter-pel luma (6-tap) stays a stretch goal.

## P5. Conformance and test plan

**Models** (Python, then ffmpeg). Each case writes SPS/PPS
(`h264hdr --num-ref-frames 1 --deblocking-off`) and the slices from
`bitstream.slice_rbsp`. ffmpeg must decode with no messages, and every
frame must equal both the encoder model's recon and `recon.py`.
1. Moving synthetic content: pans in every direction, including across
   edges; static content to exercise skip; scene cuts to exercise intra.
   **20 frames, IDR 10** first, at small sizes (3×2 … 22×18 MBs).
2. The P2 targeted rule streams.
3. Then 300 frames.

**RTL benches** (cocotb, then Verilator). Each is checked against its
model, with random valid/ready gaps and T2 checkers:

| Bench | Model | Checks |
|---|---|---|
| `p_mvpred` | `mvpred` | |
| `p_refwin` + MemModel | `refstore` | random latency/gaps; `win_ok` never with a missing tile; overwrite rule asserted; poison |
| ME/S1 | `me.decide_p_mb` | evaluated (MV, SAD, cost) list bit-exact in SAD-unit order, final decision and record |
| MC fetch | `encode_p_mb_s2` | prediction |
| S1 → S2 → S3 integration bench | model streams | byte-exact |

**Integration** (`sim/hardh264/regress.py --profile new`). The profile
already sets `--num-ref-frames 1 --deblocking-off`, plain decode and
`idr_interval=10`, passed as `TB_IDR_INTERVAL`. The new core's Verilator
`tb.cpp` must:
- read `TB_IDR_INTERVAL` and drive the §4.4 registers: `slice_type`,
  `idr`, `frame_num` mod 16 (0 at IDR), `idr_pic_id`, and
  `ref_base`/`rec_base` ping-pong;
- host the C++ memory model (with poison and random latency) for both
  the reference store and the D8 input feeder;
- dump the recon of every frame for comparison with ffmpeg's decode.

Runs: 20 frames at IDR 10 per case, then 300 frames
(see question U2 for sizes); then `stress.py` with back-pressure on NAL
out and on both reference-store channels.

### First model runs (2026-12-11, `check_pframes.py`)
`sim/h264/models/check_pframes.py` writes the P slices as S3 will: the
mvd and the "MV == skip MV" flag come from S1's record (`mvpred` via
`PDecision`), not from `bitstream.Picture`. So an `mvpred`/`MvContext` bug
shows up as a wrong decoded MV, i.e. a pixel mismatch. Every slice is also
compared with `bitstream.slice_nal`'s bytes, and `recon.py` (own reference
chain) with the model recon. Tiny sizes only, `nice -n 19`, < 20 s CPU per
process.
- **ME streams** (`--group me`): 41 cases, all pass.
  - Content: static, static + noise, pans by even/odd amounts, fast pans
    (10, 6), out-of-range pans (36, 0) and (0, 18), moving objects, noise,
    scene cuts at 4 and 13.
  - 32×32 … 176×144, cropped sizes included (40×24, 72×40, 100×60,
    168×136), 1-MB-wide/high pictures, QP 0/12/26/40/51, IDR 10.
  - Two smoke cases in odd-MV mode (16-point refinement) also pass.
  - P-picture MBs (12,798): skip 27 %, P16 19 %, intra 54 %. Bits/frame
    are per case in the output.
  - About 98 s CPU for the whole group (split it in later runs).
- **Rule streams** (`--group rules`): 28 cases with forced random
  decisions, all pass.
  - Decisions: intra / P16 / zero-residual skip records, MVs in and out of
    the picture.
  - Sizes 16×16 … 176×144, ≤ 11 frames each.
  - Every required label in `REQUIRED` is hit: the 8.4.1.3 branches for
    coded P16, each 8.4.1.1 zero clause and the mvp path for coded
    P_Skip, intra A/B/C, C→D with D inter/intra/unavailable, all edge
    positions, trailing skip runs, all-skip slices, 1-MB-wide/high
    pictures.
  - The ME streams alone miss only `SKIP/single-B`.
- **300 frames**, 64×48, IDR 10 (`--group long`), mixed segments: pans up
  to 12 px/frame, objects, cuts.
  - QP 22 and QP 36: both pass (frame count, types, every frame exact).
  - About 15 s CPU each.
- **Mutations** (scratchpad copies loaded with `--model-dir`, run on the
  `rules_80x64` streams). Caught by ffmpeg pixel mismatches:
  - wrong median;
  - median tie broken toward C;
  - single-refIdx rule dropped;
  - skip MV not zeroed when A has a zero MV;
  - no C→D;
  - D re-read from the row store;
  - intra A treated as unavailable for skip;
  - wrong chroma MV scale (this one also by recon.py).

  Not caught: dropping B = C = A (8.4.1.3.1). With one reference and one
  16×16 partition that mutant is equivalent: checked identical on all
  1,296 neighbour combinations. The RTL may omit the rule.
- **ME-path streams do not catch mvpred mutants** at these sizes. The
  synthetic motion is too uniform: on three ME cases the wrong-median
  mutant differs on 0 of 288 MBs. The forced rule streams are what
  checks the MV prediction.
- **Found (quality, not conformance):** the predictive search has no step
  larger than ±2 pel, so motion is only found if a candidate (neighbour,
  co-located, mvp) already lies within 2 pel of it.
  - A uniform 10 × 6 pel/frame pan at 176×144 codes 99 % intra, and a
    (−4, 2) pan 32 % intra.
  - Moving content needs an MV seed to start from. Decided (user,
    2026-12-11): ±2 refinement is good enough for Phase 6b; a coarse
    search is a later TODO in PLAN.md ("Later TODOs (quality)").

## As built: Track P phase 1 (2026-12-11)

Standalone blocks in `rtl/h264/p/`, each with a cocotb bench (Icarus,
`sim/h264/run.py <bench>`) and broken variants (`run_variant.py <bench>
BUG=k`, each must fail). Nothing is instantiated in `h264_core` yet
(phase 2, below). Even integer MVs, 8 refinement points (U1).

| Block | File | What | Bench |
|---|---|---|---|
| MV predictor | `p_mvpred.v` | P2: mvp, P_Skip MV, raw A/B/C, co-located store | `p_mvpred` |
| Window cache | `p_refwin.v` | P1: refill controller on the §4.2 read channel, luma 24 + chroma 12 BRAM36 banks, aligner | `p_refwin` (+ `p_recwr`) |
| Recon writer | `p_recwr.v` | P1: S2 recon blocks → 384-B tile writes | `p_refwin` |
| ME | `p_me.v` | P3: candidates, SAD passes, cost, ring | `p_me` |
| Decision | `p_pdec.v` | P4: forced skip / intra / P16 | `p_s1` |
| MC fetch | `p_mc.v` | P4: prediction buffer (2 slots) | `p_s1` |
| S1 P path | `p_s1.v` | sequencer: mvpred → ME → decision → MC | `p_s1` |

Bench support: `sim/h264/refmem.py` (cocotb memory model of both §4.2
channels after `refstore.MemModel`: random latency, ≤ 4 outstanding,
gaps, poison), `sim/h264/pseq.py` (model sequences with the per-MB S1
inputs and decisions), harnesses `sim/h264/tb/{refwin_tb,me_tb,p_s1_tb}.v`.

### Bench results (Icarus, 2026-12-11)
| Bench | Volume | Result | Broken variants (all must fail) |
|---|---|---|---|
| `p_mvpred` | 1,412 MBs, picture sequences, mb_width 1–8 | mvp, skip MV, A/B/C, co-located exact on every MB; all mvpred branches and all 36 non-slice `check_pframes.REQUIRED` labels hit (min 4) | median tie toward C, skip not zeroed, no C→D, D re-read, single-refIdx dropped: 5/5 fail |
| `p_refwin` | 1x1 … 9x4 MBs, 2–3 pictures each, fast and slow S1 | 1,971 luma + 1,100 chroma reads exact, 448 written tiles exact, refill order, overwrite and window-resident rules, poison, 0 checker errors | no overwrite rule, early `win_ok`, column-bank rotation, tile valid at first beat: 4/4 fail; `p_recwr`: block into the next MB's slot, tile address step 256: 2/2 fail |
| `p_me` | 686 MBs of model sequences (1x3 … 11x9, QP 0–51) + directed ties | every evaluated (MV, SAD, cost) in order, best MV/cost, `skip_ok`/skip SAD bit-exact | ties to the later eval, no de-dup, ring clipped: 3/3 fail |
| `p_s1` | 382 MBs, 276 of them in P pictures (incl. an IDR restart), real `p_refwin` + memory model | inter/intra, MV, mvd, `rec_skip`, forced skip and the 24-row prediction exact on every P MB, MV context from the hardware's own decisions; median 112 cycles per P MB | P-slice mb_type bits omitted, no forced skip, chroma MV not halved: 3/3 fail (mvpred / ME / window variants: their own benches) |

**Cycles** (no stalls): ME go → done mean 72.3, max 82 per MB at 176×144
(sketch: 30 + 38 = 68; each dependent phase drains window latency 7 + SAD
4 + sum/cost 3). Whole P path (`p_s1`, mb_go → record, intra costs ready,
window resident): median 112 (mvpred 5, ME ~72, decision 3, MC 24, hand
shakes). The sketch's S1 total of 168 assumed ME and intra on one SAD unit
in series; see the Phase 2 SAD decision.

**Resources** (yosys `synth_xilinx -family xc7`, per block, no P&R; LUT
= logic LUTs, LUT-RAM counted separately as RAM32M × 4):

| Block | LUT | LUT-RAM | FF | BRAM36 | DSP | Spec §6 estimate |
|---|---:|---:|---:|---:|---:|---|
| `p_refwin` (cache, refill, aligner), after the area pass | 3,170 | 8 | 2,990 | 36 | 13 | aligner + ME control 2,000 LUT / 24 BRAM; chroma 400 LUT / 12 BRAM |
| `p_recwr` | 300 | | 540 | 4 | 1 | (refstore FIFOs: 2 BRAM36 for both) |
| `p_me` | 1,210 | 380 | 1,840 | | 1 | (in "ME control") |
| `p_mvpred` (incl. co-located store) | 420 | | 290 | 4.5 | | (context store) |
| `p_mc` | 420 | 440 | 210 | | | 400 (chroma MC) |
| `s1_sad64` (one unit, for the SAD decision) | 1,570 | | 790 | | | 2,000 |

- **Aligner area pass** (orchestrator request, 2026-12-11; `sim/h264/tools/r3b/synth.sh`):
  `p_refwin` 6,254 → 3,168 logic LUT (−49 %), FF 2,958 → 2,990, DSP 13 →
  13, longest LUT/carry path 12 → 12 (it is in the refill controller's
  request logic, not in the aligner). Two changes, latency unchanged (7):
  - **merged rotation**: stage 5 rotates each physical row bank's 24 bytes
    (bank order) circularly by s = x mod 8; stage 6 selects the row bank
    and rotates by whole words (column bank m). Exact because the wanted
    byte W[s + c] = V[(8m + s + c) mod 24]. Replaces a 12:1 rotation over
    768 bits followed by an 8:1 byte shift over 512 bits.
  - **`EVEN` parameter (default 1)**: v1 reads luma only at even x and y
    (even MVs, rows 4q, MB origins), so s has 4 values and the row
    rotation 2; `EVEN = 0` keeps the general aligner for odd MVs (phase 2
    of U1), verified by `RW_ODD=1 run_variant.py p_refwin EVEN=0
    --expect-pass`. An odd read with `EVEN = 1` is flagged in simulation.
  - **Multipliers kept in DSPs**: the 12 `lq · wpl` products cost no LUT;
    a table would add ~150–200 LUT of adders while LUTs are the scarce
    resource (13 of 220 DSP48).
- `p_mc` first inferred its prediction buffer as flip-flops (two write
  ports per bank); rebuilt as single-write-port LUT-RAMs (luma 4 × 8 ×
  128, Cb and Cr 16 × 64).

### Settled in implementation (deviations from the sketch marked *)
- **p_mvpred.** As sketched: A register, 1-row store with a registered
  read, D ← B ← C shift register; at a row start entries 0 and 1 are read
  in two cycles. Fixed latency 4 (mb_start → pred_valid). The 8.4.1.3.1
  B = C = A rule is kept (one mux) although provably a no-op.
  The **co-located store lives in p_mvpred** (it shares the MB address
  and the read-at-start / write-at-result timing): 18-bit entries {inter,
  mvx 9 bit, mvy 8 bit} in quarter-pel (±64 × ±32 pel), 2K × 18 per BRAM36,
  so 4 BRAM36 at 1080p as planned; the MB address is counted inside.
- **p_refwin.**
  - * **No refill FIFO**: beats go straight into the cache (`rd_ready` is
    always 1); the overwrite rule is checked at request time, which is
    safe because S1 progress only grows. Saves the spec's 4 KB read FIFO.
  - * **No lead limit** beyond `MAX_OUT` = 4 outstanding tiles and the
    overwrite rule (the refill may run up to ~2 MB rows ahead; that is
    what the overwrite rule allows anyway).
  - Chroma bank address `{line mod 24, word >> 1}` (stride 64, no
    multiplier; same depth as `refstore.chroma_bank`). Luma address
    `lq · wpl + word / 3` with a 4 × 7-bit product; /3 as
    `(v · 171) >> 9` (exact for v < 512).
  - `win_ok` is a function of registers only, so it refers to the next MB
    in the cycle after `s1_done`.
  - Read ports: luma (4 × 16 px, **any** integer x) and chroma (8 px of
    one line) are independent and usable in the same cycle; fixed latency
    7 (input reg, divmod/slot, bank address, BRAM, BRAM output reg,
    row/column-bank rotation, byte shift).
- **p_recwr.** * **16 MB assembly slots** (6 KB; 4 banks by row mod 4,
  192 × 64 bit, 32-bit write enables: 4 BRAM36) instead of a 4 KB FIFO
  behind a tiler: S2 delivers 4×4 blocks of up to two MBs interleaved, so
  a tile can only be written once all 24 blocks are in. A block is written
  in one cycle (no S2 back-pressure in steady state), a beat read in one.
  With the refill FIFO gone the net change is +2 BRAM36 against the
  spec's 2 for both FIFOs; NSLOT = 4 in LUT-RAM (~350 LUT, 0 BRAM) is the
  fallback.
- **p_me.** Candidate stage 3 cycles (to-even, clip, de-dup), then one
  window read per cycle (4 per MV), source rows and window block to the
  SAD unit, the 4 totals summed, cost = 16 SAD + λ·bits with
  se(v) = 2·bitlen(|v|) + 1, strict-less compare in evaluation order.
  The SAD unit is outside `p_me` (ports) so S1 can choose to share it.
  The skip MV's SAD is eval 0's whenever `skip_ok`.
- **p_pdec.** Registered, one cycle; `SKIP_SAD_THR` (Qstep/6 since
  2026-12-11, decision 4) and `LAMBDA16` as tables. Intra delta bits: I_NxN +4; I_16x16 +2/+4/+2/+2 for m = 0..3.
- **p_mc.** 4 luma + 16 chroma reads issued in 16 cycles on both ports,
  done 24 cycles after `go`. The prediction buffer is 2 slots × 24 rows ×
  128 bit in the S1 source layout (rows 16–23 = {Cr, Cb}), 4 LUT-RAM banks
  by row mod 4 (a luma result = 4 rows in one cycle).
- **p_s1.** One FSM; the intra costs may arrive any time after `mb_go`
  (latched). I pictures: every MB intra at once (keeps the MV and
  co-located stores consistent). `s1_done` after the MB's last window
  read (after MC for inter MBs, after the decision for intra MBs).

## Phase 2 integration plan (Track P, written 2026-12-11; built the same day)

Started after the orchestrator's go (R4 milestone passed). The plan below
was followed; "Phase 2 as built" right after it lists where the
implementation settled details or differs.

### 1. `h264_core` ports and frame control
- **Per-frame fields** (sampled at `start && !busy`, spec §4.4): add
  `ref_base[31:0]`, `rec_base[31:0]`. `slice_type` = P becomes supported:
  `err_unsupported` only for values the core cannot code (none left in v1;
  keep the flag, tie the P case off). `me_ref_pts` / `lambda_sel` stay
  absent (8 points and `LAMBDA16` are fixed in v1).
- **§4.2 read channel** (new outputs/inputs): `rd_req_valid`,
  `rd_req_ready`, `rd_req_addr[31:0]`, `rd_req_len[5:0]`, `rd_valid`,
  `rd_ready`, `rd_data[63:0]`, `rd_last` → `p_refwin`.
- **§4.2 write channel**: `wr_req_valid`, `wr_req_ready`,
  `wr_req_addr[31:0]`, `wr_req_len[5:0]`, `wr_valid`, `wr_ready`,
  `wr_data[63:0]`, `wr_last` ← `p_recwr`.
- **`rec_*`**: `s2_ipred`'s recon port now feeds `p_recwr` inside the
  core. Keep `rec_valid/rec_data/rec_blk/rec_mbx/rec_mby` as a
  *monitor* output (`rec_valid` = the internal transfer; `rec_ready`
  removed) so `test_core.py`'s recon checks keep working without
  back-pressure power over the pipeline. The Verilator `tb.cpp` dumps the
  recon from the memory model's REF buffer after `done` instead.
- **`done`** additionally waits for `p_recwr.written == r_nmb` (every
  write accepted: "all writes acknowledged before done") and
  `!p_refwin.busy`.
- **Start sequencing**: `go` pulses `p_refwin.start` only for P pictures
  and `p_recwr.start` for every picture (an IDR-interval-1 option to skip
  writes is not needed in v1). `p_s1.frm_start`/`frm_p` with
  `s1_intra`'s frame command.
- **Abort** (`prst`): `p_refwin`, `p_recwr` and `p_s1` reset with the
  pipeline; read data still in flight after an abort must be drained:
  `p_refwin` keeps `rd_ready` = 1, and an aborted frame is followed by an
  IDR (no reads), so in-flight beats are discarded by a "drop" counter of
  outstanding beats (small addition to `p_refwin`: count accepted
  requests × 48 − received beats, ignore data while `start` has not come;
  today it flags `rd_valid && !active` as an error).
- **Status**: `st_skip_count` from `h264_mbwriter` (already counts),
  add `st_inter_count` (P16 + skip) if the PS wants it (optional).

### 2. S1
- **`s1_intra`** (R3's module, the one change the sketch allows): export
  its decision costs as outputs `mb_cost4[21:0]`, `mb_cost16[21:0]`
  (the existing `cost4`/`cost16` registers, valid with `mb_valid`).
  `mb_i16mode` is already an output. In P pictures `s1_intra` runs exactly
  as in I pictures (D4: costs on source, top row from the context store).
- **`p_s1`** next to `s1_intra`, fed the same source rows: `cur_we` =
  the luma rows of the S1 row adapter (`s1a_*` FIFO pops of rows 0..15 of
  each MB, i.e. `s1a_v && s1_sp_ready` with a row counter < 16) — the
  same 128-bit rows `s1_intra` loads. `mb_go` when both blocks are idle
  and the MB's luma rows are in (a counter in the core).
  `ic_valid/ic_cost4/ic_cost16/ic_i16mode` = `s1_intra`'s `mb_valid`
  (first cycle) and the exported costs.
- **Record merge** (new, in `h264_core`, ~40 lines): the S1 record to S2
  and to `h264_coefbuf` is the pair (`s1_intra` record, `p_s1` record);
  it is offered when both are valid, and both are acknowledged in the
  same transfer. Fields: `kind` = `p_s1.d_inter ? P16 : (mb_i16 ? I16 :
  I4)`; intra modes from `s1_intra`; `mv`, `mvd`, `skip` (`rec_skip`),
  prediction slot from `p_s1`. In I pictures `p_s1` answers intra at once.
- **SAD unit: decided (orchestrator, 2026-12-11): option (a), a second
  `s1_sad64` for the ME.** Reasons: timing before area (D9) and the
  1080p60 headroom; (b) has no margin against 168 and 82-cycle ME MBs
  exceed it. This supersedes the spec's "one shared SAD unit" wording
  (`docs/h264-core.md` §2 / §6; as-built row AB16). The analysis:
  Spec §2/§6 assume one 64-PE unit
  shared by intra and ME. Measured: ME 72 cycles per MB on average (82
  max; every dependent phase drains window latency 7 + SAD 4 + cost 3),
  `s1_intra` ~88 per MB of which ~41 are its SAD passes and ~17 its
  decision. Two options:
  - **(a) recommended: a second `s1_sad64` for `p_me`.** ME and intra run
    concurrently; S1 per P MB ≈ max(ME, intra) + decision + MC ≈ 115–130
    cycles (`p_s1` alone: median 112). Cost 1,570 LUT + 790 FF (yosys,
    above). No change to `s1_intra` beyond the cost export.
  - **(b) shared unit, phase-gated:** `s1_intra` loads and computes its
    parameters while the ME runs, and starts its SAD phase only after
    `p_me`'s `done` (one new input, `sad_go`, gating its SAD-phase start;
    the SAD input mux selects by phase, results by tag bit). S1 per P MB
    ≈ 5 + 72 + 41 + 17 + 3 + 24 ≈ 162 cycles: inside the 168 budget with
    no margin (82-cycle ME MBs exceed it), still inside 1080p60's 204.
  Per-cycle interleaving of ME and intra passes is not attractive: the ME
  would need a SAD-slot reservation 8 cycles ahead (window reads cannot
  wait) and `s1_intra` a per-cycle stall.
- **MC → S2**: `p_s1`'s prediction buffer read port and `pb_free` go to
  `s2_ipred`.

### 3. S2 (`s2_ipred`, `s2_xform`)
- **`s2_ipred` record inputs**: add `mb_inter` and `mb_pslot`. For an
  inter MB:
  - prediction of every block = the prediction-buffer rows
    (`pb_rd/pb_slot/pb_row` → `pb_data` one cycle later, 128-bit rows in
    the source layout: luma rows 0–15, chroma rows 16–23 as {Cr, Cb});
    the 32-bit row slice of block (bx, by) is
    `pb_data[32·bx +: 32]` of row 4·by + r (chroma: 64-bit half by
    component, then 32-bit by cx). This replaces the intra generator's
    output mux, at the same pipeline stage (the prediction register).
  - readiness: no intra dependency (no recon wait, no MB-level
    parameters); the per-index MB order and slot-ownership rules still
    apply (`s2_xform`'s chroma-DC input contract and the shared slot
    use); I16 luma DC path unused, chroma DC used.
  - `out_inter` = `mb_inter` (today tied 0): `s2_xform` already has the
    inter path (`in_inter`: rounding f = 1/6, no I16 DC) — it is tested
    by `test_s2_xform` with `inter=True` blocks.
  - recon still updates the edge registers and the context store (an
    intra MB right of / below a P MB predicts from it).
  - `pb_free` pulses when the inter MB has issued all 24 blocks (the
    slot's rows are no longer needed).
  - neighbour mode context for I4x4 mode prediction: an inter neighbour
    counts as "not I4x4" → DC (8.3.1.1: `dcPredModePredictedFlag` is 0,
    mode 2 for a non-I4x4 neighbour in a P slice with
    constrained_intra_pred 0). `s1_intra` must see the same: its
    row/left mode context gets "DC" for P MBs (a 2-line change in the
    S1 context update, driven by the merged record's kind).
- Nothing else changes in `s2_xform`.

### 4. S3 records
- `h264_coefbuf` FIFO entries gain `kind[1:0]` (2 = P16), `skip`,
  `mvdx[11:0]`, `mvdy[11:0]` (pushed with the merged record);
  `r_kind` = the stored kind instead of `h_i16 ? 1 : 0`.
- `h264_mbwriter`: `slice_p` = the frame's slice type, `rec_skip`,
  `rec_mvdx/y` from the FIFO (ports exist, tied 0 today). P_Skip (CBP 0
  and skip) is decided there already (AB10).
- `h264_slicehdr`: `slice_p` from the frame (port exists).

### 5. Core-level test plan
1. `test_core.py` gains P pictures: the model is
   `me.encode_p_frame` (+ `encode_i_frame`) with the S1 record writer of
   `check_pframes.p_slice_nal`; per frame NAL bytes and recon equal, then
   ffmpeg decode == recon (the `check_pframes` pattern). The memory model
   (`refmem.RefMem`, random latency, poison) serves both §4.2 channels;
   `ref_base/rec_base` ping-pong per `refstore.AddrMap.bases`.
2. **20-frame smoke** at IDR 10, 3×2 … 11×9 MBs, a few QPs and the
   `check_pframes --group me` content kinds (static, pans, objects,
   cuts), random gaps / back-pressure.
3. **300 frames at small sizes** (64×48 … 352×288, U2) through
   `sim/hardh264/regress.py --profile new` with `TB_IDR_INTERVAL=10`:
   Verilator `tb.cpp` (R4's) gets the C++ memory model (poison, random
   latency, both channels), drives `slice_type`, `idr`, `frame_num`
   mod 16, `idr_pic_id`, `ref_base/rec_base`, and dumps each frame's
   recon from the REF buffer.
4. 1080p: short smoke only (a few frames).

## Phase 2 as built (2026-12-11)

- **Core ports** as planned: `ref_base`, `rec_base`, both spec 4.2
  channels; `rec_ready` removed, `rec_*` is a monitor of the blocks
  `p_recwr` takes. `err_unsupported` stays in the status, always 0.
  `busy` also covers `p_refwin` / `p_recwr` (open memory transactions).
- **Aborts**: `p_refwin` and `p_recwr` stay on `rst` and get `abort` (the
  pipeline-reset pulse): no new requests; a request already offered
  completes, outstanding reads drain, an accepted write finishes from its
  full slot; `busy` until then. (Decided here: the plan's drop counter
  became this simpler rule.)
- **S1**: `s1_intra` exports `mb_cost4/mb_cost16` and takes `mb_inter`
  (sampled with its record transfer) for the mode context. `p_s1` gets
  rows 0–15 of each MB from the S1 row FIFO tap and starts after row 15;
  `ic_valid` = the first cycle of `s1_intra`'s `mb_valid`. The ME has its
  own `s1_sad64` (decision (a)). Record merge: S2 / coefbuf get the record
  when both `s1_intra` and `p_s1` are valid; `mb_i16` is forced to 0 for
  inter MBs.
- **S2** (`s2_ipred`): `mb_inter`, `mb_pslot`; inter blocks are ready at
  once (older-MB rules kept), skip the chroma parameter step, take their
  prediction from the buffer (read every cycle at the P0 stage's next
  block / row), set `out_inter`; `pb_free` after the MB's last row.
  The MB setup (top-row read, plane parameters) still runs for inter MBs:
  it keeps the top-left chain exact and costs no issue slots.
- **S3**: coefbuf FIFO carries `inter`, `skip`, `mvdx`, `mvdy`; `r_kind` 2
  for P16; `slice_p` to the slice header and MB writer. Status:
  `st_intra_count` counts intra MBs, `st_skip_count` coded P_Skip MBs.
- **Benches**: `test_core.py` runs every picture against `refmem.RefMem`
  (both channels, poison cleared at each IDR) and adds P sequences from
  the model (t6 smoke, t7 contents / shapes / gaps); `tb_core.cpp` has a
  C++ memory model of both channels (latency, gaps, ready, poison) and
  codes non-IDR frames as P (`TB_P=0` for I only).

### Phase 2 results
All in [06b-results.md](phases/06b-results.md), "Track P":
- `run.py core`: 7/7, P sequences byte-exact and ffmpeg-exact;
- `regress.py --profile new`: 20-frame smoke 4/4; quick 54/54 three
  ways (P, `TB_P=0`, gaps + back-pressure + slow memory); 300 frames at
  small sizes 6/6; 1080p 3-frame smoke 2/2;
- P pictures at 123–128 cycles/MB.

## Open questions

### Decided by the user (2026-12-11)
- **U1. Even integer MVs suffice for the Phase 6b exit.** Odd MVs with
  bilinear chroma stay a step-7 item that does not block the exit.
- **U2. Long-sequence conformance (300 frames, IDR every 10) runs at small
  sizes only** (e.g. 352×288, all QPs); 1080p only as short smoke runs.
  The phase file's exit wording is updated (31c611f).

### Settled here (recommendation taken; easy to revisit)
1. `bitstream.py` is not changed. `mvpred.py` is a standalone copy
   checked against it. Follow-up: make `bitstream.py` import `mvpred`
   once R1's benches and `check_streams.py` can be re-run.
2. Candidate order is skip, mvp, zero, A, B, C, col. The first evaluated
   wins cost ties; P16 wins ties against intra.
3. Out-of-area candidates are clipped into the area; out-of-area
   refinement points are dropped. Even rounding is toward zero.
4. Skip handling: bits(skip MV) = 1, and the forced-skip threshold is
   Qstep/6 mean |residual| (`SKIP_SAD_THR[QP]` =
   int(256 · 0.625 · 2^(QP/6) / 6), 26 … 9,654, 14 bit in `p_pdec`).
   No intra-in-P bias.

   **Tuning knobs (orchestrator, tuned 2026-12-11).** The knobs are the
   forced-skip threshold and an intra-in-P penalty
   (intra cost · (1 + 2^−s) + c·λ). They were chosen by BD-rate (PSNR-Y)
   on the bit-exact model: crowd_run, old_town and minecraft, three
   16×10-MB crops of the 1080p frames each, 6 frames (I + 5 P), QP
   20/26/32/38. The static picture was measured on two crops (24×24 and
   30×24 MBs, 4 frames). BD-rate vs the old setting (Qstep/8, no bias),
   mean of the 3 clips:

   | setting | BD-rate | static P_Skip |
   |---|---:|---|
   | threshold 0 (no forced skip) | +0.2 % | |
   | Qstep/16 | +0.0 % | |
   | **Qstep/6 (chosen)** | **+0.4 %** | 100 % / 99.7–99.9 % |
   | Qstep/5 | +1.3 % | 100 % / 99.9 % |
   | Qstep/4 | +2.2 % | 100 % / 99.9 % |
   | Qstep/3, Qstep/2 | +3.9 %, +6.7 % | |
   | intra + 8λ | −0.2 % | |
   | intra − 4λ (bonus) | +0.2 % | |
   | intra · 1.25 | +0.5 % | |
   | intra · 0.875 (bonus) | +1.6 % | |
   | Qstep/4 with intra · 1.25, · 1.5, + 8λ, + 24λ | +2.2 … +3.5 % | |

   Static P_Skip is the mean over P pictures 1–3. The old setting gave
   93.6–96.8 % on the static crops at most QPs (100 % at QP 32 on one
   crop, 99.8 % at QP 38 on the other).
   - **The intra bias is not the gap.** Every penalty or bonus tried is
     within ±0.5 %, or worse. Penalising intra cuts the intra share a lot
     (old_town QP 20: 44 % → 10 % at · 1.25), but the bits do not go
     down. With the ±2-pel search, the intra MBs in P pictures are
     mostly MBs the ME cannot predict, so the source-based intra estimate
     (D4) is optimistic only in the static corner case. The +100 %
     IDR-10 gap to x264 comes from the search (range, odd and sub-pel
     MVs, one partition), not from this decision.
   - **The skip threshold costs bits above ~Qstep/6.** Forcing the skip
     MV on more MBs blocks better MVs and intra. Qstep/6 is the smallest
     setting tried that gives ≥ 99 % P_Skip on the frozen picture (the
     flat ±2 offsets the I picture leaves, zero-MV SAD 409–544 at QP 26,
     against 537 now and 403 before). Its +0.4 % (+0.1 / +0.3 / +1.0 %)
     is within crop-sampling noise.
   - RTL check (`eval_6b.py`, whole 1080p frames): see
     [06b-results.md](phases/06b-results.md), "P-mode decision tuning".
   - Not changed: bits(skip MV) = 1 and the luma-only comparison.
5. Intra-in-P reuses `s1_intra` unchanged plus a P-slice mb_type bit
   delta on its chosen cost. Only the cost export is new.
6. P vs intra is compared on luma only in v1.
7. Co-located MVs live in 4 BRAM36, single buffer, read before write.
   The DDR array is the fallback.
8. Refill order and the just-in-time rule are as in P1. There is no
   cross-frame overlap (start waits for done).
9. Odd-MV refinement uses the 16-point two-ring mode, so the 60p headroom
   (D10) is kept with the intra/drain overlap. 24 points is a 30p-only
   `me_ref_pts` setting.
10. The MV context lives in S1's own row store with the B/C/D shift
    register; A is in registers.
11. There is no picture-edge clamping in v1 (settled here; the spec is
    silent on it).
    - At very small sizes most MBs are edge MBs, and motion toward an
      edge then falls back to intra (seen in the self-test).
    - At 1080p, 4.6 % of MBs are edge MBs.
    - Measure the loss in step 9; clamping in the aligner (P1) is the
      fix if it matters.

## Next runs (when the VM is quiet)
1. Done (2026-12-11, `check_pframes.py --group me`; results in P5):
   `me.py` on 20-frame synthetic sequences at several sizes and QPs,
   with streams decoded by ffmpeg and checked against recon.
2. Done (`check_pframes.py --group rules`): the targeted MV-prediction
   rule streams (P2 step 2) through ffmpeg.
3. (Not planned for now, user 2026-12-11.) Corpus statistics with `me.py` on a few 1080p frames per clip. Pure
   Python takes minutes per frame. Collect:
   - shares of skip, P16 and intra;
   - P bits/MB;
   - the edge loss;
   - data to tune `SKIP_SAD_THR` and the skip bias.

   Then feed the P mix into `cycle_model.py --section p60`, adding the
   16-point and overlap variants.
4. If the 2,000-cycle frame overhead is re-checked: `check_schedule`
   lead and stalls at 120×68 with a latency model.
