# sim/h264: Phase 6b new-core simulation and models

| File | What |
|---|---|
| `run.py` | cocotb benches for the new Verilog RTL (`rtl/h264/`) under Icarus; `run.py checkers` tests the protocol checkers (`rtl/h264/sim/`) |
| `cycle_model.py` | Transaction-level cycle model of the proposed core (`docs/h264-core.md` §3, A3); also runs the old core's configuration as validation |
| `test_s2_xform.py` | bench `run.py s2_xform`: S2 transform loop (`rtl/h264/s2/`) against `models/xform.py`, all QPs, extremes, random gaps/back-pressure; reports loop latency L and rows/cycle |
| `s2_broken.py` | self-test of that bench: builds deliberately broken S2 variants (`S2_BROKEN_*` defines) and checks each one fails |
| `models/xform.py` | S2 reference model: forward 4x4, quantiser, dequant 8.5.10-8.5.12, inverse, recon, I16 luma DC and chroma DC paths |
| `models/check_xform.py` | cross-check of `models/xform.py`: its levels coded by `models/bitstream.py`, decoded by ffmpeg, == its recon and `models/recon.py`'s |
| `models/bitstream.py` | S3 reference model: slice header, MB layer (skip runs, mb_type, Intra4x4 mode prediction, CBP, mvd from the MV predictor, P_Skip decision), residual with nC, EP, NAL (CAVLC from `sim/hardh264/cocotb/cavlc_model.py`) |
| `models/recon.py`, `models/check_streams.py` | decoder-side recon of the same MB records; `check_streams.py` builds random streams and checks ffmpeg decodes them silently and pixel-equal to `recon.py` |
| `models/gen_cavlc_tables.py` | writes `rtl/h264/h264_cavlc_tables.vh` from the CAVLC model's tables |
| `test_cavlc.py` | bench `run.py cavlc`: `h264_cavlc` (K = 2) vs the CAVLC model, 100k adversarial blocks (`CAVLC_BLOCKS`), corners incl. ±2063 at every suffixLength, cycles/block |
| `test_packer.py` | bench `run.py packer`: `h264_pack_arb` + `h264_packer` vs bit writer + `ebsp`, EP corners, syntax-order and free arbitration, throughput |
| `test_s3.py` | bench `run.py s3`: whole S3 (slice header, MB writer, coefficient feeder, CAVLC, arbiter, packer) on `check_streams.py` pictures, slice NALs byte-exact vs `models/bitstream.py`; `highrate`: cycles/MB and word split at 670–2,000 bits/MB on model-coded pictures (R1b) |
| `run_variant.py` | runs a bench with toplevel parameters overridden, e.g. `run_variant.py cavlc BUG=1`: deliberately broken variants must fail |
| `test_p_mvpred.py` | bench `run.py p_mvpred` (Track P, P2): `rtl/h264/p/p_mvpred.v` vs `models/mvpred.py` on picture sequences, rule and `check_pframes.REQUIRED` coverage |
| `test_p_refwin.py`, `refmem.py` | bench `run.py p_refwin` (P1): window cache / refill `p_refwin.v` and recon writer `p_recwr.v` vs `models/refstore.py`; `refmem.py` is the cocotb memory model of the spec §4.2 channels (random latency, gaps, poison) |
| `test_p_me.py`, `pseq.py` | bench `run.py p_me` (P3): ME `p_me.v` vs `models/me.py`, evals bit-exact, cycles/MB; `pseq.py` makes model P sequences with the per-MB S1 inputs |
| `test_p_s1.py` | bench `run.py p_s1` (P2–P4): S1 P path `p_s1.v` (mvpred, ME, decision, MC) with the real window cache and memory model vs `me.encode_p_frame` |
| `mbstats.py` | Per-MB statistics of a Baseline CAVLC stream (MB bits, header bits, every CAVLC syntax element's length per block): input of the cycle model |

## Cycle model

```bash
source pynq/env.sh
# once: per-MB stats of frame 0 of the corpus runs (~15 s per stream)
for d in build/h264/runs/*_6b; do for q in 12 16 20 24 28; do
  nice sim/h264/mbstats.py $d/hh_qp$q/stream.264 -o build/h264/mbstats/$(basename $d)_qp$q.json.gz
done; done
# A1 strips (raw bench output, no SPS/PPS): --size 320x32, named a1_<strip>.json.gz
nice sim/h264/cycle_model.py                    # full report, middle 4 MB rows per frame
nice sim/h264/cycle_model.py --section budget   # validate|loop|budget|sweep|corpus|pframes|refstore|p60
nice sim/h264/cycle_model.py --rows 0 --section validate   # whole frames (minutes)
nice sim/h264/cycle_model.py -L 22 --order zorder --coef-slots 2   # what-if
nice sim/h264/cycle_model.py -K 1 --section p60   # CAVLC levels per cycle (default 2)
```

The first use of each stats file writes a compact binary copy next to it
(`*.mbs.bin`); later runs read only that. Memory stays below ~100 MB
(printed on stderr). Run one instance at a time on the shared VM.
