# Coarse motion search study (task Q1)

Scripts behind `docs/todo-q1-coarse-me.md`: coarse-search options of the
bit-exact model (`sim/h264/models/me.py`, `MeParams.gmv / ring / probe /
late / psad / dec4 / full`; all off by default) measured on synthetic pans
and on 1080p crops of the corpus clips.

- `coarse.py` runs the model. Every stream is decoded by ffmpeg and
  compared with the model's reconstruction.
  - `prep`: frames 0–9 of crowd_run, old_town, minecraft, csgo to
    `build/h264/coarse/src` (the corpus is read from the main checkout).
  - `pans --cfg A,B`: synthetic pans and a scene cut (`PANS` in the
    script), 480×272, 10 pictures (I + 9 P), QP 26. Prints the P mix, P
    bits/MB and the intra share of each P picture.
    `--clip-pan crowd_run:10,6` pans frame 0 of a clip instead;
    `--size 960x544` changes the picture size.
  - `clips --cfg A,B`: a crop of the 1080p frames (default 40×24 MBs at MB
    (16, 16)), QP 20/26/32/38, 10 frames, IDR every 10.
  - `bd BASE`: BD-rate (PSNR-Y, `eval_6b.bd_rate`) of each cfg against
    BASE, per clip, plus the P mix and evaluations per MB.
  - `list`: the configurations (`CFGS`).
  - The SAD of the study runs in numpy on the reference picture (same
    values as the window-cache model; `--slow-sad` uses the model's reads).
    Synthetic textures are cached in `build/h264/coarse/worlds`.
- `mvfield.py CLIP`: full-search motion field of source frames (numpy, no
  encoder): the most frequent MVs and what a longer search could gain in
  SAD.
- `synth.sh`: yosys `synth_xilinx` of `p_me` with the coarse search off and
  on, and of `p_coarse`: LUT, FF, longest LUT path.

Results go to `build/h264/coarse/` (`pans.jsonl`, `clips.jsonl`, JSON
lines). The runs of the doc are copied to
`docs/phases/data/q1-coarse-me/`.

```sh
source pynq/env.sh
C=sim/h264/tools/coarse_me/coarse.py
$C prep
nice -n 19 $C pans --only pan_m4_2,pan_10_6,pan_m24_12,pan_36_0,cut_pan \
    --cfg base,vote,probe1l,probe2l,vote_probe1l,vote_probe2l,vote_probe1,probe1,psad8,cross8,dec4,full
nice -n 19 $C clips --cfg base,vote_probe1l,full,dec4
$C bd base
```

One configuration takes about 4 ms per MB (a 40×24 crop, 10 frames, 4 QPs
and 3 clips: 10 to 30 minutes on the shared VM).
