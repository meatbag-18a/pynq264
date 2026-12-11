# Simulation-only protocol checkers (Phase 6b)

Every file here is wrapped in `` `ifdef SIM `` and is never part of a
synthesis source list. The benches compile with `-DSIM` (`sim/h264/run.py`
does), so the modules exist there and nowhere else.

| Module | Checks |
|---|---|
| `vr_check` | valid/ready: no X on valid/ready; once `valid && !ready`, valid stays high and data stays identical until the transfer; optionally no X data while valid |
| `port_owner_check` | shared write port: write enables one-hot-or-zero; with `CHECK_GRANT=1` also arbiter grants (one-hot, only to a requester, held until the owner's `done` pulse, writes and `done` only from the owner) |
| `liveness_check` | start/done: each item done within `N` cycles, up to `DEPTH` open in order, no done without start; busy/progress: at most `N` busy cycles without a progress pulse |

All three report the same way: one `$display` line per violation (time,
`NAME`, what; the first `MAX_MSG` of them), a sticky `error` output and an
`n_err` counter. `FATAL=1` makes the first violation `$fatal`. `rst`
clears state and counters, so read them before resetting the DUT. Outputs
update on the rising edge; sample them on the falling edge.

## Interfaces

```verilog
vr_check #(.W(8), .NAME("vr"), .CHECK_DATA_X(1), .FATAL(0), .MAX_MSG(20))
  (.clk, .rst, .valid, .ready, .data[W-1:0],
   .error, .n_err[31:0], .n_xfer[31:0]);

port_owner_check #(.N(2), .NAME("port"), .CHECK_GRANT(0), .FATAL(0), .MAX_MSG(20))
  (.clk, .rst, .we[N-1:0], .req[N-1:0], .gnt[N-1:0], .done[N-1:0],
   .error, .n_err[31:0], .n_txn[31:0]);   // req/gnt/done: tie 0 if CHECK_GRANT=0

liveness_check #(.N(1000), .DEPTH(1), .NAME("live"), .FATAL(0), .MAX_MSG(20))
  (.clk, .rst, .start, .done, .busy, .progress,
   .error, .n_err[31:0], .outstanding[31:0], .n_done[31:0], .max_lat[31:0]);
```

Timing rules, in rising edges:
- `liveness_check` start/done: a done at most `N` edges after the edge
  that saw its start passes (`N=0`: same edge); an item still open on
  edge `N+1` is reported once. A start and done on the same edge with
  nothing open is a zero-latency item. With a full queue, start and done
  on the same edge is legal.
- `liveness_check` busy/progress: `N` consecutive busy edges without
  progress pass; the `(N+1)`th is reported once, and the check re-arms on
  progress or `!busy`.
- `port_owner_check` grant: a transaction runs from the first edge with
  `gnt[i]` to the edge with `done[i]` (both may be the same edge); `gnt`
  must stay exactly `1<<i` throughout.

## Attaching to a design

Icarus has no `bind`, so instantiate the checkers under `` `ifdef SIM ``
inside the DUT (or in a bench harness) next to the interface they watch:

```verilog
`ifdef SIM
    vr_check #(.W(32), .NAME("mb_core.coef_out")) u_chk_coef (
        .clk(clk), .rst(rst), .valid(coef_valid), .ready(coef_ready),
        .data(coef_data), .error(), .n_err(), .n_xfer());
    liveness_check #(.N(2000), .DEPTH(2), .NAME("mb_core.mb")) u_chk_mb (
        .clk(clk), .rst(rst), .start(mb_start), .done(mb_done),
        .busy(1'b0), .progress(1'b0),
        .error(), .n_err(), .outstanding(), .n_done(), .max_lat());
`endif
```

A cocotb bench can then assert on the counters through the hierarchy,
e.g. `assert dut.u_chk_coef.n_err.value == 0` at the end of each test
(or set `FATAL=1` to stop at the first violation). Add
`rtl/h264/sim/*.v` to the bench's sources (see `CHECKERS` in
`sim/h264/run.py`).

## Tests

`sim/h264/run.py checkers` (bench `sim/h264/test_checkers.py`, harness
`sim/h264/tb/checkers_tb.v`): a deliberately broken producer violates each
rule and the checker must flag it with the exact count, on the right
edge; correct traffic with random stalls (10k transfers, 10k arbitrated
transactions, 10k start/done items) must raise nothing.
