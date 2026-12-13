# Odd integer MVs: measurement tools (task Q2)

Scripts behind `docs/todo-q2-odd-mv.md`. Run from the repository root
after `source pynq/env.sh`. Output goes to `build/h264/odd_mv/`.

| Tool | What |
|---|---|
| `oddmv.py prep` | Frames 0–9 of crowd_run, old_town and minecraft at 1080p into `build/h264/odd_mv/src` (`--corpus` names the clip directory). |
| `oddmv.py run VARIANT [--check]` | Encodes 1080p crops with the bit-exact model (`me.py`), IDR every 10. One JSON line per (variant, clip, crop, QP): per-frame bits, MSE, P_Skip, intra and odd-MV counts, ME evaluations. `--check` decodes each stream with ffmpeg and compares it with the model reconstruction. |
| `oddmv.py pan VARIANT --v=DX,DY` | The same on a synthetic pan: a crop of frame 0 that moves by (DX, DY) luma pel per picture. |
| `oddmv.py variants` | Lists the variants (`MeParams` and refinement passes). |
| `report.py RES.jsonl ...` | BD-rate (PSNR-Y) of every variant against `base` per clip, the P mix, evaluations and `p_me` cycles. `--md` prints a Markdown table. |
| `synth.sh TOP TAG "P=V ..." FILE...` | yosys `synth_xilinx -flatten` of one block with `SYNTHESIS` defined and parameters set: cells, LUT and FF totals, `ltp`. `RTL_DIR` points it at another tree. Run it under `flock build/todo_heavy.lock`. |

Defaults: crops `0:28:16:10,50:8:16:10,90:48:16:10` (MB units), 10
frames, QP 20/26/32/38. One variant takes 4–15 min, depending on how
busy the VM is. The model is not fast (about 5 ms/MB).

```sh
T=sim/h264/tools/odd_mv
$T/oddmv.py prep
for v in base r1 r1c2 r2c1; do nice -n 19 $T/oddmv.py run $v --check; done
$T/report.py build/h264/odd_mv/res.jsonl
flock build/todo_heavy.lock $T/synth.sh p_refwin refwin_oddx "ODDX=1" p/p_refwin.v
```

RTL benches with odd MVs (the harness parameter and the bench's model
setting must match):

```sh
RW_ODDX=1  sim/h264/run_variant.py p_refwin ODDX=1 --expect-pass
ME_ODD=r1  sim/h264/run_variant.py p_me ODD=1 RING=1 --expect-pass
PS1_ODD=r1 sim/h264/run_variant.py p_s1 ODD=1 RING=1 --expect-pass
CORE_ODD=r1 sim/h264/run_variant.py core ODD_MV=1 ME_RING=1 --expect-pass
VFLAGS="-GODD_MV=1 -GME_RING=1" OUT=build/h264/vl_core_odd sim/h264/verilator/build_core.sh
```

The measured results are in `docs/phases/data/q2-odd-mv/`.
