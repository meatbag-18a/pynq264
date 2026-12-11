# P-mode decision tuning tools

Scripts behind the 2026-12-11 tuning of the P4 decision knobs
(`docs/h264-pframes.md`, "Settled here", decision 4;
`docs/phases/06b-results.md`, "P-mode decision tuning").

- `tune.py` encodes 1080p crops with the bit-exact model (`me.py`), with
  the knobs patched in at run time:
  - the forced-skip threshold, `SKIP_SAD_THR = int(256 · 0.625 · 2^(QP/6) / thr_div)`;
  - an intra-in-P bias, intra cost ± (cost >> |ishift|) + ic·λ.

  Each run uses IDR every 10 and appends one JSON line per
  (cfg, clip, crop, QP) to `build/h264/tune/res.jsonl`. Each line holds
  per-frame bits, luma MSE, P_Skip and intra counts. The RTL is not
  involved; the model is bit-exact with it.
- `bd.py` takes the BD-rate (PSNR-Y, `eval_6b.bd_rate`) of each cfg
  against a base cfg, per clip. Rate is the bits summed over all crops
  and frames; PSNR comes from the pooled MSE. It also prints the P mix
  and bits.
  - The mean covers the natural clips only. Static BD-rate is dominated
    by the I frames, so it is meaningless.
  - Mix entries read `cro20:s0/i16/pb679`: crowd_run at QP 20, P_Skip
    0 %, intra 16 %, 679 P bits/MB.

## Reproducing the sweep

Run from the repository root after `source pynq/env.sh`. The model takes
about 3 ms/MB, so one setting takes about 2 min. Run one at a time,
under `nice -n 19`.

```sh
T=sim/h264/tools/tune
$T/tune.py --prep        # frames 0-9 of crowd_run, old_town, minecraft, static
C=0:28:16:10,50:8:16:10,90:48:16:10
for c in base:8:0:0 t16:16:0:0 t6:6:0:0 t5:5:0:0 t4:4:0:0 t3:3:0:0 t2:2:0:0 t0:1e9:0:0 \
         s2:8:2:0 b3:8:-3:0 c8:8:0:8 cm4:8:0:-4 t4s2:4:2:0 t4s1:4:1:0 t4c8:4:0:8 t4c24:4:0:24; do
    nice -n 19 $T/tune.py --cfg $c --crops $C --frames 6
done
for c in base:8:0:0 t6:6:0:0 t5:5:0:0 t4:4:0:0; do       # static picture
    nice -n 19 $T/tune.py --cfg $c --clips static --crops 0:20:24:24,76:20:30:24 --frames 4
done
$T/bd.py base
```

The 2026-12-11 results are in
`docs/phases/data/p6b-pdec-tune/model_sweep.jsonl`. To redo the table
without rerunning, use
`$T/bd.py base --res docs/phases/data/p6b-pdec-tune/model_sweep.jsonl`.
