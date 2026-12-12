# F2 formal hand-off: proofs of the H.264 core's arbiters and schedulers

This package runs the SymbiYosys jobs of fpga-video-mirror's F2 task
(`PLAN.md`, "Later TODOs (verification)"; spec `docs/h264-core.md` §5) on a
faster host. It needs no repository checkout: the formal jobs, the RTL they
read (unchanged copies of `rtl/h264/`), and the pinned tools are inside
(`MANIFEST` lists the commit and the tool versions).

## Run it
Requirements:
- Linux x86-64 with glibc ≥ 2.41 (Debian 13 or newer);
- python3 (for sby; its `click` module is bundled in `pylib/`).

yosys, yosys-abc, yosys-smtbmc, sby and z3 are in `bin/`, their shared
libraries in `lib/`.

```bash
tar xzf formal_f2.tgz && cd formal_f2
./run.sh                       # every task in TASKS; checks SHA256SUMS first
./run.sh pack_arb core_sched:bmc_deep    # a subset: job, or job:task
tail -f RESULTS.txt            # one line per finished task
```

Options (environment):
- `PARALLEL=n` tasks at once (default: the smaller of the core count and
  RAM / 4 GB). Every task is single-threaded.
- `NICE=` nice level (default 10).
- `TSCALE=n` multiplies every timeout in `TASKS` (default 1).

When it ends, `results-formal_f2.tgz` holds `RESULTS.txt`, the sby logs
and any counterexample / cover traces. Send that file back.

## The jobs

| Job | Design under test | Harness |
|---|---|---|
| `s2_arb` | `s2/s2_qarb.v`, S2 quantiser port arbiter | abstract AC / luma DC / chroma DC requesters with fairness bounds |
| `pack_arb` | `h264_pack_arb.v`, S3 packer input arbiter (N = 3) | abstract sources and packer; sequencer `allow` as in `h264_mbwriter`, or free |
| `ipred_sched` | `s2/s2_ipred.v`, S2 I4x4 wavefront issue scheduler | port level: MB records in raster order (picture 1–4 MBs wide), abstract s2_xform returning recons in any order |
| `core_sched` | `h264_core.v` glue (frame control, input broadcast, S1 row FIFO, record join, frame end, watchdog) | blocks read as blackboxes and everted (`expose -evert`): abstract blocks with valid/ready assumptions |

Properties, per job (details in each `*_fv.v` header):
- **one-hot grant**, **grant only to a requester**, **grant held for the
  whole transaction**, **bounded liveness**;
- `ipred_sched`: a block is issued only when its s2_xform slot is free and
  its intra inputs (left / top / left MB / MB above) are reconstructed; recon
  MB position and `mb_done` order;
- `core_sched`: one record to S1, P, S2 and S3 at once; each pixel beat to
  S2 when accepted; S1 rows in order; a normal frame end has exactly W × H
  MBs in and done; the watchdog ends a stuck frame within `wd_limit` + 2
  unstalled cycles.

## Tasks, expected run time and pass criteria

`RESULTS.txt` gives per task a verdict: `OK` (the result matches the
task's expectation), `FAIL` or `TIMEOUT`, plus sby's status and the time.
`OK` for an `expect fail` task (the `*broken*` ones) means the deliberately
broken variant was caught.

| Task | What | Expected time | Pass |
|---|---|---|---|
| `s2_arb:prove` | k-induction (depth 18) | < 2 min | OK |
| `s2_arb:cover` | handoff covers (depth 40) | < 10 min | OK |
| `s2_arb:prove_broken` | grant not held (`S2_BROKEN_ARB`) | < 2 min | OK (fails as expected) |
| `pack_arb:prove`, `prove_any` | k-induction (depth 8) | < 2 min | OK |
| `pack_arb:cover`, `cover_any` | covers (depth 16) | < 2 min | OK |
| `pack_arb:prove_broken` | lock register tied to 0 | < 1 min | OK (fails as expected) |
| `ipred_sched:bmc`, `cover`, `prove_broken` | shallow (depth 40) | minutes | OK |
| `core_sched:bmc`, `cover`, `prove_broken` | shallow (depth 24) | minutes | OK |
| `core_sched:prove`, `ipred_sched:prove` | unbounded, `abc pdr` | unknown, up to the 8 h timeout | OK = proof; TIMEOUT = inconclusive (then the `bmc_deep` task is the result) |
| `*:bmc_deep` | BMC depth 160 (core) / 200 (ipred): more than one MB of handshakes | hours | OK |
| `ipred_sched:live` | bounded liveness, fair environment, depth 200 | hours | OK |
| `*:cover_deep` | deep covers (a frame / an MB completes, two MBs issuing, ...) | hours | OK |
| `core_sched:bmc_broken_fifo`, `ipred_sched:bmc_broken_ovl` | deep broken variants | hours | OK (fails as expected) |

The F2 task counts as done when every task is `OK`, except that a
`TIMEOUT` of a `prove` (pdr) task is acceptable if its `bmc_deep` is `OK`
(the spec asks for k-induction where possible, otherwise BMC deeper than
one MB of handshakes). A `FAIL` of a non-broken task is a finding: the
counterexample trace is in `out/<job>_<task>/engine_0/*.vcd`.

The expected times for the deep tasks are guesses (the development VM could
run only the shallow tasks). Memory: the shallow tasks need < 1 GB; budget
4 GB per deep task.
