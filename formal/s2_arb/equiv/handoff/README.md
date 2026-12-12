# Equivalence hand-off package: s2_xform before vs after the s2_qarb extraction

This package checks that the H.264 core's S2 transform block (`s2_xform`)
behaves identically before and after its quantiser-port arbiter was moved into
its own module (`s2_qarb`). It runs yosys's equivalence passes
(`equiv_make`, `equiv_struct`, `equiv_simple`, `equiv_induct`, `equiv_status
-assert`) on the two revisions. It needs no repository checkout and no other
tools. `MANIFEST` names the two revisions and the yosys build.

Background: fpga-video-mirror PLAN.md, "Later TODOs (verification)", first
bullet; `formal/README.md`, section `s2_arb/equiv/`.

## Run it
Requirements:
- Linux x86-64 with glibc ≥ 2.38 and libstdc++ with GLIBCXX_3.4.32
  (Debian 13 or newer, Ubuntu 24.04 or newer);
- coreutils `timeout`, `pgrep` (procps).

Tcl, libffi, readline and tinfo are bundled in `bin/lib`; yosys's data files
are in `share/yosys`.

```bash
tar xzf equiv_s2arb_f1.tgz && cd equiv_s2arb_f1
./run.sh            # in screen/tmux, or: nohup ./run.sh > /dev/null 2>&1 &
tail -f run.log     # a progress line every 5 min
cat RESULTS         # one line per check when done
```

Options (environment): `CHECKS="full"` runs only the full check;
`TIMEOUT=8h` per check (default 12h); `NICE=` (default 10);
`STATUS_MIN=` (default 5).

## The checks
They run one after another; yosys uses one core.

| check | what | expected | time |
|---|---|---|---|
| `cut` | glue + arbiter; the unchanged submodules (`s2_fwd`, `s2_quant`, `s2_ldc`, `s2_cdc`, `s2_fifo`, `s2_inv`) cut: nets into them compared, nets out of them shared free inputs | PASS, 427 of 427 `$equiv` cells | ~1 min |
| `cut_broken` | as `cut`, the "after" side built with `S2_BROKEN_ARB` (grant not held) | FAIL (negative control: the method sees a real difference) | ~1 min |
| `full` | the whole `s2_xform` flattened on both sides, submodules included | PASS | unknown, see below |

`run.sh` exits 0 only if every check gave its expected result.

**Run time of `full`:** not measured. On the 2-vCPU dev VM, with a nextpnr
job running beside it, it was still in `equiv_simple` after ~30 min and was
killed. On an idle modern desktop core expect roughly 0.5 to a few hours.
The progress lines show the pass yosys is in and how many `$equiv` cells
`equiv_simple` has tried so far. Memory: not measured; the peak RSS is
logged and written to `RESULTS`. Plan for up to ~4 GB.

## Pass / fail criteria
- **PASS:** `out/full/equiv.log` ends with `Equivalence successfully proven!`
  and `Of those cells N are proven and 0 are unproven.` `RESULTS` shows
  `full PASS`.
- **FAIL:** `equiv_status -assert` stops with `ERROR: Found N unproven
  $equiv cells`. This means "not proven", not necessarily "different":
  `equiv_simple -seq 2` / `equiv_induct -seq 2` can fail to prove a true
  equivalence whose registers don't match by name. Send back the log: the
  `Trying to prove ... failed` lines name the cells.
- **TIMEOUT / ERROR(rc=…):** no answer; send back `run.log` and the
  `stdout.txt` of the check.

Send back: `RESULTS`, `run.log` and `out/*/equiv.log` (gzipped).
