# Carry-chain area tools (Phase 7, closure plan step 4)

Behind "Carry chains" in `docs/phases/07-results.md`. Plain Python 3 and bash;
`source pynq/env.sh` first, outputs under `build/carry/`.

| file | what |
|---|---|
| `ysjson.py` | line-based reader of a yosys `write_json` netlist (the ~100 MB mode A netlist without `json.load`'s ~1.5 GB) |
| `carry_map.py` | maps every CARRY4 chain of a yosys netlist to RTL (`src`), by module and kind; live/dead positions, S source classes, nextpnr's extra feed-out positions; `--tsv` one row per chain |
| `small_alu_map.v` | techmap rule: small `$alu` (optionally only with a constant operand) to plain logic instead of CARRY4 |
| `small_alu_eq.v` | operators for `equiv_opt` over `small_alu_map.v` |
| `synth_variant.sh` | mode A synth with one yosys step inserted before `synth_xilinx`'s `fine`, then `area.sh` pack |
| `place_ab.sh` | placement-only runs of the mode A netlist, fork default vs `-o carry-trim=on` |
| `freed_luts.py` | after placement: which unconnected (dropped) carry positions hold other logic in their LUTs |

Examples:

    python3 rtl/h264/eval/carry/carry_map.py build/mode_a_draft/top.json --lines 60 \
        --tsv build/carry/mode_a_chains.tsv
    STAGE=pack OUT=build/carry/mode_a VARIANTS="new=pynq/opt/bin/nextpnr-himbaechel \
        trim=pynq/opt/bin/nextpnr-himbaechel:-o carry-trim=on" rtl/top/area.sh
    # equivalence of the techmap rule
    yosys -p "read_verilog rtl/h264/eval/carry/small_alu_eq.v; proc; opt; alumacc; \
        equiv_opt -assert techmap -D SMALL_ALU_MAX=8 -map rtl/h264/eval/carry/small_alu_map.v t:\$alu"
    NEXTPNR_ARGS="-o carry-trim=on" OUT=build/carry/carry_test_trim rtl/h264/eval/carry_test/run.sh
    python3 rtl/h264/eval/carry/freed_luts.py build/carry/carry_test_trim/routed.json

`carry_map.py` terms:
- **live** position: its O or CO, or a later position's, is read outside the chain.
- **dead** position: above the last live one. yosys pads every `$alu` to a
  multiple of 4 (`arith_map.v`); nextpnr (without `-o carry-trim=on`) gives each a
  GND feed-through LUT on S.
- **pass-through S**: S is one signal (a flip-flop, a constant, another chain's
  output, an inverter): the S LUT holds no logic of its own.
- kinds: `add` (O used), `cmp` (only CO used); `k` suffix when every live S is a
  pass-through (an operand is constant: counters, `x + k`).
- chains without a `src` come from `maccmap` (multi-operand sums); they are named
  `maccmap:<net>` after a visible net they drive.
