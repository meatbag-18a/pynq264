# Congestion analysis tools (Phase 6b step 8)

These are the scripts behind "Run 3 cluster and congestion" in
`docs/phases/06b-results.md`. Every script is plain Python 3. The big JSON
files are streamed once into a pickle, which keeps the peak at ~170–280 MB
instead of loading 70–120 MB of JSON whole.

| script | input | output |
|---|---|---|
| `yosys_index.py` | yosys `top.json` | pickle: cells, net names by bit |
| `pnr_index.py` | nextpnr `--write` JSON (packed, placed or routed) | pickle: cells with bel x/y, ports, net names |
| `families.py` | yosys pickle + `place_metrics.txt` | worst paths grouped by start/end register |
| `rudy.py` | placed pickle | RUDY demand map, module shares, longest and high-fanout nets |
| `lut_density.py` | placed pickle (+ `PRJXRAY_DB_DIR`) | LUT-site occupancy per 8×8-tile bin |
| `heatmap.py` | `--router2-heatmap` prefix + iteration | overuse by wire type, by location, by net |
| `carry_di.py` | packed pickle | CARRY4 DI source classes (T2 analysis) |
| `ff_bypass.py` | placed pickle | FFs in carry slices that use the AX–DX bypass |
| `hier_labels.py` | placed pickle | hierarchy label per cell (name, driven net, neighbours); LUT positions and spread per label |
| `region_check.py` | placed pickle, `-o region-labels` file | nextpnr `-o region` (fork): cells and LUT positions per prefix, constrained cells inside/outside the rectangle, agreement with `hier_labels.py` |

Example (run 2):

    python3 pnr_index.py build/h264/pnr_core/placed.json /tmp/p2.pkl
    python3 rudy.py /tmp/p2.pkl /tmp/lab2.pkl
    python3 lut_density.py /tmp/p2.pkl
    python3 yosys_index.py build/h264/pnr_core/top.json /tmp/idx.pkl
    python3 families.py /tmp/idx.pkl build/h264/pnr_core*/place_metrics.txt
    python3 heatmap.py build/h264/pnr_core_t2fit/heat/h 1

Module labels in `rudy.py` are a heuristic: a cell takes the hierarchy of
its output's net name, or the majority label of its neighbours.
