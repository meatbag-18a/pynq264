# Mode A core, Track P (Phase 6b step 7): P-frame design sketch

Status: **sketch, 2026-12-11**. Refines [h264-core.md](h264-core.md)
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
   SAD(skip) ≤ `SKIP_SAD_THR[QP]` (mean |residual| ≤ Qstep/8; a tuning
   knob), choose P16 with the skip MV.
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
   Qstep/8 mean |residual|. Both are to be tuned on the corpus.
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
