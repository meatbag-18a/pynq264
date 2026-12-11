# sim/h264: Phase 6b new-core simulation and models

| File | What |
|---|---|
| `run.py` | cocotb benches for the new Verilog RTL (`rtl/h264/`) under Icarus; `run.py checkers` tests the protocol checkers (`rtl/h264/sim/`) |
| `cycle_model.py` | Transaction-level cycle model of the proposed core (`docs/h264-core.md` §3, A3); also runs the old core's configuration as validation |
| `test_s2_xform.py` | bench `run.py s2_xform`: S2 transform loop (`rtl/h264/s2/`) against `models/xform.py`, all QPs, extremes, random gaps/back-pressure; reports loop latency L and rows/cycle |
| `s2_broken.py` | self-test of that bench: builds deliberately broken S2 variants (`S2_BROKEN_*` defines) and checks each one fails |
| `models/xform.py` | S2 reference model: forward 4x4, quantiser, dequant 8.5.10-8.5.12, inverse, recon, I16 luma DC and chroma DC paths |
| `models/check_xform.py` | cross-check of `models/xform.py`: its levels coded by `models/bitstream.py`, decoded by ffmpeg, == its recon and `models/recon.py`'s |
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
