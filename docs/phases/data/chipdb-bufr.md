# chipdb with BUFR on the xc7z020 (2026-12-16)

Background: tx-D (branch `worktree-agent-a4363967c541bcdb3`, `docs/phases/data/tx-D.md` §3) found that
BUFR can't be placed on the xc7z020. The cause is a missing `site_type_BUFR.json` in the zynq7 site
metadata. This note covers the fix in the fork and a chipdb built with it. Nothing else in the repo changed.

## Fork change (local only, not pushed)

`himbaechel/uarch/xilinx/meta` is **a nested submodule** of the nextpnr fork: openXC7's
`nextpnr-xilinx-meta` (pinned at `e87f1b16`), not a directory of the fork itself. meatbag-18a has no
fork of that repo. So the change takes two local commits:

- **meta** (`pynq/src/nextpnr/himbaechel/uarch/xilinx/meta`), branch `zynq7-bufr` at `e87f1b16`:
  - commit `da0d3e60` adds `zynq7/site_type_BUFR.json`, an unchanged copy of `artix7/site_type_BUFR.json`;
  - sha256 `26780572615ff1431bb521f714eccf4c73a1948e35a24c1690b890d58ae974a2`, the same as artix7's and virtex7's copies.
- **nextpnr fork**, branch `zynq7-bufr` at `4ed0f189`: commit `4701144c` moves the meta gitlink to
  `da0d3e60`. `.gitmodules` still gives openXC7's URL.
- **Before either can be pushed**, `nextpnr-xilinx-meta` needs a meatbag-18a fork, and `.gitmodules`
  on `zynq7-bufr` must point to it (the user decides). `da0d3e60` exists only in this machine's
  submodule.
- Both commits are by meatbag-18a (local git config). The pinned checkout is back at `4ed0f189` with meta at
  `e87f1b16`, and the main repo's status is unchanged.

## Chipdb

`build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin` (new file; nothing was overwritten):

| | size (bytes) | sha256 |
|---|---|---|
| `-dspsdf` (old) | 39,884,693 | `6a519eeb4a2ef961d103e7733b177cc4d8f9fb00846fd65fea75b26c1d4fe666` |
| `-dspsdf-bufr` (new) | 39,887,165 (+2,472) | `437d54fff6f9e2c690d2ea6b4082d2a5d0d503a15732e890d7ef9fea592a5bb2` |

**Recipe.** `build/dspsdf/gen.sh` (the `-dspsdf` chipdb: X-Ray's delays plus DSP48E1 SDF fragments, no
`--timing-cal`), run from a copy of the fork at `4701144c`:

- The copy is under `build/chipdb-bufr/src/`: `git archive` of `himbaechel/uarch/xilinx` and
  `himbaechel/himbaechel_dbgen`, plus the meta tree at `da0d3e60`.
- The generator finds the meta directory relative to its own path (`xlbase/meta/artix7` → `zynq7`), so
  neither `pynq/opt` nor the pinned checkout was involved.
- `gen/` is unchanged from `12e6afcf` (the `-dspsdf` generator) to `4ed0f189`.

Script: `build/chipdb-bufr/gen.sh`, run as `build/heavy.sh nice -n 19 build/chipdb-bufr/gen.sh`. It
starts only when MemAvailable is at least 3.5 GB, and it refuses an existing output.

```
python3 build/chipdb-bufr/src/himbaechel/uarch/xilinx/gen/xilinx_gen.py \
    --xray "$PRJXRAY_DB_DIR/zynq7" --device xc7z020 --bba build/chipdb-bufr/xc7z020-dspsdf-bufr.bba
bbasm -l build/chipdb-bufr/xc7z020-dspsdf-bufr.bba build/chipdb/chipdb-xc7z020clg400-1-dspsdf-bufr.bin
```

`python3` is `pynq/opt/venv` CPython 3.13.5, as in the `-dspsdf` recipe. Timing and output:

- Generation plus bbasm took 77 s. The whole call took 2 min 37 s, including the wait for a lock slot.
- Peak RSS was not measured: the VM has no `/usr/bin/time`.
- Apart from the dates, the log matches `build/dspsdf/gen.log` (pip check, 168 DSP fragments, 7413 tile shapes).
- Log: `build/chipdb-bufr/gen.log`.

## Checks

All runs use the cp31 binary (`build/handoff/cp31/bin/nextpnr-himbaechel`, fork `4ed0f189`).

**(a) BUFR test design.** The design is tx-D's `tbio_top`, mmcm variant: `MMCME2_ADV_X1Y2`
CLKOUT0 drives a BUFIO and a `BUFR_DIVIDE 5` into four OSERDES pairs on the HDMI OUT pins. Script:
`build/chipdb-bufr/tbio/run.sh <chipdb> <dir>`, with `--freq 100 --seed 1`.

- **Old chipdb:** still fails with `ERROR: Unable to place cell 'r1.br', no BELs remaining to
  implement cell type 'BUFR_BUFR'`.
- **New chipdb:** nextpnr exits 0, and `fasm2frames` and `xc7frames2bit` pass.
  - Utilisation shows BUFR 1/16 and BUFIO 1/16.
  - Fmax: `l0.clk_x1` 512.30 MHz at 148.61 MHz.
  - The FASM contains (HCLK_IOI3_X185Y130, plus the PERF path from the MMCM):
  ```
  CMT_TOP_L_LOWER_B_X178Y113.CMT_L_LOWER_B_CLK_PERF3.CMT_LR_LOWER_B_MMCM_CLKOUT0
  HCLK_CMT_L_X178Y130.HCLK_CMT_MUX_PHSR_PERFCLK2.HCLK_CMT_MUX_MMCM_MUXED3
  HCLK_IOI3_X185Y130.HCLK_IOI_IO_PLL_CLK2_DMUX.HCLK_IOI_IOCLK_PLL2
  HCLK_IOI3_X185Y130.HCLK_IOI_IO_PLL_CLK2.HCLK_IOI_IO_PLL_CLK2_DMUX
  HCLK_IOI3_X185Y130.HCLK_IOI_IOCLK2.HCLK_IOI_BUFIO_O2
  HCLK_IOI3_X185Y130.BUFIO_Y0.IN_USE
  HCLK_IOI3_X185Y130.HCLK_IOI_RCLK2.HCLK_IOI_IO_PLL_CLK2_DMUX
  HCLK_IOI3_X185Y130.HCLK_IOI_RCLK_BEFORE_DIV0.HCLK_IOI_RCLK2
  HCLK_IOI3_X185Y130.BUFR_Y2.IN_USE
  HCLK_IOI3_X185Y130.BUFR_Y2.BUFR_DIVIDE.D5
  HCLK_IOI3_X185Y130.HCLK_IOI_BUFR0_CE.HCLK_RCLK_DIV_CE0
  HCLK_IOI3_X185Y130.HCLK_IOI_BUFR0_CLR.HCLK_RCLK_DIV_CLR0
  HCLK_IOI3_X185Y130.HCLK_IOI_RCLK2RCLK0.HCLK_IOI_RCLK_OUT0
  ```
  - The index pairs `BUFR_Y2` ↔ wires `*0` and `BUFIO_Y0` ↔ `BUFIO_O2` are consistent: they follow
    `tile_type_HCLK_IOI3.json`. There, site X0Y2's BUFR uses `RCLK_BEFORE_DIV0`/`RCLK_OUT0`/`BUFR0_CE`,
    and site X0Y0's BUFIO uses `IO_PLL_CLK2`/`BUFIO_O2`. Features are named by site Y.
  - Not run on hardware.
- **Control** (the same design, x1 on a BUFG instead of the BUFR, `X1_BUFG=1`): the FASM is
  byte-identical with both chipdbs (`be35a2cd…`), so are the frames and Fmax (506.07 MHz). The `.bit`
  files differ only in the header timestamp.

**(b) No other change: the mode A placement re-timed.** `rtl/h264/eval/placement/refine.sh` was
run with `FOCUS=none`, on `build/whatif/P7m/p7m.place` (package cp31, plan D93), once with each
chipdb. The script used is `build/chipdb-bufr/refine_db.sh`, a copy of `refine.sh` that takes the
chipdb from `$CHIPDB` and uses `heavy.sh`.

- **`.place` files are chipdb-specific.** The first run with the new chipdb stopped at once:
  `-o place-from: cell 'b.idc.ctl$intcell$CTRL_DUP_0' is fixed at X185Y78/IDELAYCTRL_X0Y0.IDELAYCTRL
  by a constraint, the file says X185Y78/BUFR_X0Y0.BUFR`.
  - Cause: `dump.sh` stores *bel indices*. In HCLK_IOI3 tiles the four new BUFR bels now come before
    IDELAYCTRL, which moves its index from 4 to 8.
  - The placement was dumped again with the new chipdb: `build/chipdb-bufr/dump_db.sh` (a copy of
    `dump.sh`) on `build/cp31_core/P7m/placed.json`. All 76,847 lines are the same except that one cell
    (`14771 4` → `14771 8`). The `.bels` files (bel names) are identical.
  - So **any `.place` dumped with an older chipdb needs a re-dump (or that one-line edit) before it is
    used with the new chipdb.** Placed JSONs store bel names and are not affected.
- Refinement results (old 137 s, new 147 s):

| clock | old chipdb | new chipdb |
|---|---|---|
| b.rxp.tclk_g | 502.77 | 502.77 |
| b.aud.a.clk_px | 172.50 | 172.50 |
| b.aud.a.clk_sys | 173.07 | 173.07 |
| b.clk_core | 88.14 | 88.14 |
| aclk | 110.24 | 110.24 |

- Timing cost (1962) and wirelength (1,468,629) are identical. `place_metrics.txt` and
  `place_hops.txt` are byte-identical.
- The bels of all 76,847 cells in the two `placed.json` files are the same.
- The old-chipdb result also equals `build/whatif/P7m/base` (earlier today).

**Not checked:**

- Routing a mode A design with the new chipdb. No full route on the VM; only the routing of the
  small test design was checked.
- The `-dspcal` and plain variants: not regenerated, as asked.
- The installed `pynq/opt` meta copy: unchanged. A future `install.sh` doesn't pick up the change
  until the fork pin moves.

Scratch files (scripts, logs, runs): `build/chipdb-bufr/`.
