// liveness_check: simulation-only bounded-liveness checker (Phase 6b).
//
// Two independent checks; tie the inputs of the one you don't use to 0.
//
// start/done (e.g. MB start / MB done):
//   Items are counted in order: each start opens one item, each done closes
//   the oldest open one. Up to DEPTH items may be open at once.
//   1. Every item is closed within N cycles: a done at most N rising edges
//      after the edge that saw its start (N=0 means start and done together).
//      An item still open N+1 edges after its start is reported once.
//   2. done never comes with no item open (start and done in the same cycle
//      with nothing open is a zero-latency item and is fine).
//   3. No more than DEPTH items open (the extra start is reported and dropped).
//
// busy/progress (e.g. a unit that must emit a beat now and then):
//   4. While busy, at most N consecutive cycles pass without a progress
//      pulse. A stall is reported once (on its (N+1)th cycle), then again
//      only after progress or !busy re-arms the check.
//
// Reporting as in vr_check: sticky `error`, `n_err`, MAX_MSG lines, FATAL.
// `outstanding` is the number of open items, `n_done` the number closed,
// `max_lat` the largest start-to-done latency seen. rst clears everything.
`ifdef SIM
`timescale 1ps / 1ps
module liveness_check #(
    parameter N       = 1000,
    parameter DEPTH   = 1,
    parameter NAME    = "live",
    parameter FATAL   = 0,
    parameter MAX_MSG = 20
) (
    input              clk,
    input              rst,
    input              start,
    input              done,
    input              busy,
    input              progress,
    output reg         error,
    output reg [31:0]  n_err,
    output reg [31:0]  outstanding,
    output reg [31:0]  n_done,
    output reg [31:0]  max_lat
);
    reg [31:0] ts [0:DEPTH-1];      // start cycle of each open item
    reg [31:0] cyc, idle;
    integer    hd, tl;
    reg        rep;                 // oldest open item already reported
    reg        popped;

    initial begin
        error = 1'b0; n_err = 0; outstanding = 0; n_done = 0; max_lat = 0;
        cyc = 0; idle = 0; hd = 0; tl = 0; rep = 1'b0;
    end

    task report;
        input [8*40-1:0] what;
        begin
            if (n_err < MAX_MSG)
                $display("%0t ps: %0s: ERROR: %0s (open=%0d)", $time, NAME, what, outstanding);
            n_err = n_err + 1;
            error = 1'b1;
            if (FATAL) $fatal(1, "%0s: liveness violation", NAME);
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            error = 1'b0; n_err = 0; outstanding = 0; n_done = 0; max_lat = 0;
            cyc = 0; idle = 0; hd = 0; tl = 0; rep = 1'b0;
        end else if (^{start, done, busy, progress} === 1'bx) begin
            report("start/done/busy/progress is X or Z");
            cyc = cyc + 1;
        end else begin
            // 1: oldest open item overdue
            if (outstanding != 0 && !rep && cyc - ts[hd] > N) begin
                report("item not done within N cycles");
                rep = 1'b1;
            end
            // close the oldest open item (before opening, so a full queue
            // with start and done together stays legal)
            popped = 1'b0;
            if (done && outstanding != 0) begin
                if (cyc - ts[hd] > max_lat) max_lat = cyc - ts[hd];
                hd = (hd + 1) % DEPTH;
                outstanding = outstanding - 1;
                n_done = n_done + 1;
                rep = 1'b0;
                popped = 1'b1;
            end
            if (start) begin
                if (done && !popped)            // zero-latency item
                    n_done = n_done + 1;
                else if (outstanding == DEPTH)  // 3
                    report("more than DEPTH items open");
                else begin
                    ts[tl] = cyc;
                    tl = (tl + 1) % DEPTH;
                    outstanding = outstanding + 1;
                end
            end else if (done && !popped)       // 2
                report("done without start");
            // 4: progress while busy
            if (busy && !progress) begin
                if (idle == N) report("busy without progress for > N cycles");
                idle = idle + 1;
            end else
                idle = 0;
            cyc = cyc + 1;
        end
    end
endmodule
`endif
