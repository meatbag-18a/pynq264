// port_owner_check: simulation-only checker for a shared write port (Phase 6b).
//
// Always checked (every rising clk edge while rst is low):
//   1. we (one bit per writer) is never X/Z and is one-hot-or-zero:
//      at most one writer drives the port in a cycle.
//
// With CHECK_GRANT=1, also checks an arbiter's grant vector:
//   2. gnt is never X/Z and is one-hot-or-zero.
//   3. A grant starts only for a requester: when gnt[i] rises (no owner),
//      req[i] is high in that cycle.
//   4. A granted transaction is not interrupted: once gnt[i] is high, gnt
//      stays exactly one-hot on i up to and including the cycle with
//      done[i] (the end pulse). The next cycle the port is free again.
//      A transaction may last one cycle (gnt[i] and done[i] together).
//   5. Only the owner writes: we & ~gnt == 0.
//   6. done[i] only while i holds the grant.
// With CHECK_GRANT=0, req/gnt/done are ignored (tie them to 0).
//
// Reporting as in vr_check: sticky `error`, `n_err`, MAX_MSG lines, FATAL.
// `n_txn` counts completed grant transactions. rst clears everything.
`ifdef SIM
`timescale 1ps / 1ps
module port_owner_check #(
    parameter N           = 2,
    parameter NAME        = "port",
    parameter CHECK_GRANT = 0,
    parameter FATAL       = 0,
    parameter MAX_MSG     = 20
) (
    input              clk,
    input              rst,
    input  [N-1:0]     we,
    input  [N-1:0]     req,
    input  [N-1:0]     gnt,
    input  [N-1:0]     done,
    output reg         error,
    output reg [31:0]  n_err,
    output reg [31:0]  n_txn
);
    integer own;                    // current grant owner, -1 = none
    integer i, g;

    initial begin
        error = 1'b0; n_err = 0; n_txn = 0; own = -1;
    end

    task report;
        input [8*40-1:0] what;
        begin
            if (n_err < MAX_MSG)
                $display("%0t ps: %0s: ERROR: %0s (we=%b req=%b gnt=%b done=%b owner=%0d)",
                         $time, NAME, what, we, req, gnt, done, own);
            n_err = n_err + 1;
            error = 1'b1;
            if (FATAL) $fatal(1, "%0s: protocol violation", NAME);
        end
    endtask

    function onehot0;               // one-hot or zero
        input [N-1:0] v;
        begin
            onehot0 = (v & (v - 1'b1)) == {N{1'b0}};
        end
    endfunction

    always @(posedge clk) begin
        if (rst) begin
            error = 1'b0; n_err = 0; n_txn = 0; own = -1;
        end else begin
            if (^we === 1'bx)
                report("we is X or Z");
            else if (!onehot0(we))
                report("more than one writer");

            if (CHECK_GRANT) begin
                if (^{gnt, req, done} === 1'bx) begin
                    report("req/gnt/done is X or Z");
                    own = -1;
                end else if (!onehot0(gnt)) begin
                    report("grant not one-hot");
                    own = -1;
                end else begin
                    g = -1;
                    for (i = 0; i < N; i = i + 1)
                        if (gnt[i]) g = i;
                    if ((we & ~gnt) != {N{1'b0}})
                        report("write without grant");
                    if ((done & ~gnt) != {N{1'b0}})
                        report("done without grant");
                    if (own >= 0 && g != own) begin
                        report("grant moved/dropped before done");
                        own = -1;
                    end
                    if (own < 0 && g >= 0) begin
                        if (!req[g]) report("grant to non-requester");
                        own = g;
                    end
                    if (own >= 0 && done[own]) begin
                        n_txn = n_txn + 1;
                        own = -1;
                    end
                end
            end
        end
    end
endmodule
`endif
