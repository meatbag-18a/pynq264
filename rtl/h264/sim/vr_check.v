// vr_check: simulation-only valid/ready protocol checker (Phase 6b).
//
// Rules, checked at every rising clk edge while rst is low:
//   1. valid and ready are never X/Z.
//   2. Once valid is high and ready low (a stall), valid stays high and data
//      stays bit-identical until the transfer (valid && ready).
//   3. (CHECK_DATA_X) data has no X/Z bit while valid is high.
//
// Each violation prints one line (the first MAX_MSG of them), raises the
// sticky `error` output and increments `n_err`; with FATAL=1 it stops the
// simulation. `n_xfer` counts transfers. rst clears all state and counters.
// Never synthesised: the whole file is inside `ifdef SIM`.
`ifdef SIM
`timescale 1ps / 1ps
module vr_check #(
    parameter W            = 8,
    parameter NAME         = "vr",
    parameter CHECK_DATA_X = 1,
    parameter FATAL        = 0,
    parameter MAX_MSG      = 20
) (
    input              clk,
    input              rst,
    input              valid,
    input              ready,
    input  [W-1:0]     data,
    output reg         error,
    output reg [31:0]  n_err,
    output reg [31:0]  n_xfer
);
    reg         p_stall;            // previous edge: valid && !ready
    reg [W-1:0] p_data;

    initial begin
        error = 1'b0; n_err = 0; n_xfer = 0; p_stall = 1'b0; p_data = {W{1'b0}};
    end

    task report;
        input [8*40-1:0] what;
        begin
            if (n_err < MAX_MSG)
                $display("%0t ps: %0s: ERROR: %0s", $time, NAME, what);
            n_err = n_err + 1;
            error = 1'b1;
            if (FATAL) $fatal(1, "%0s: protocol violation", NAME);
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            error = 1'b0; n_err = 0; n_xfer = 0; p_stall = 1'b0;
        end else if (^{valid, ready} === 1'bx) begin
            report("valid/ready is X or Z");
            p_stall = 1'b0;
        end else begin
            if (p_stall && !valid)
                report("valid dropped before transfer");
            else if (p_stall && data !== p_data)
                report("data changed while stalled");
            if (CHECK_DATA_X && valid && ^data === 1'bx)
                report("data is X while valid");
            if (valid && ready) n_xfer = n_xfer + 1;
            p_stall = valid && !ready;
            p_data  = data;
        end
    end
endmodule
`endif
