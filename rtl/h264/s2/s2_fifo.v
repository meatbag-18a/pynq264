// s2_fifo: small synchronous FIFO, first-word fall-through (Phase 6b R2).
//
// Storage is a register/LUT-RAM array; rdata is the head entry (a mux of
// registers, no BRAM). The write pointer belongs to the writer, the read
// pointer to the reader (no shared counter). The FIFO never refuses: the
// writer must hold a credit (see s2_xform). In simulation, a write into a
// full FIFO or a read from an empty one is counted in n_err.
`timescale 1ps / 1ps
module s2_fifo #(
    parameter W    = 8,
    parameter AW   = 2,             // depth 2^AW
    parameter NAME = "s2_fifo"
) (
    input              clk,
    input              rst,
    input              wr,
    input  [W-1:0]     wdata,
    input              rd,
    output [W-1:0]     rdata,
    output             empty,
    output [AW:0]      count
);
    reg [W-1:0] mem [0:(1 << AW) - 1];
    reg [AW:0]  wp, rp;

    assign count = wp - rp;
    assign empty = wp == rp;
    assign rdata = mem[rp[AW-1:0]];

    always @(posedge clk) begin
        if (wr)
            mem[wp[AW-1:0]] <= wdata;
        if (rst)
            wp <= 0;
        else if (wr)
            wp <= wp + 1'b1;
    end

    always @(posedge clk)
        if (rst)
            rp <= 0;
        else if (rd)
            rp <= rp + 1'b1;

`ifdef SIM
    reg [31:0] n_err;
    initial n_err = 0;
    always @(posedge clk)
        if (rst)
            n_err <= 0;
        else if ((wr && !(rd && !empty) && count == (1 << AW)) || (rd && empty)) begin
            if (n_err < 10)
                $display("%0t ps: %0s: ERROR: %0s", $time, NAME, rd && empty ? "read when empty" : "write when full");
            n_err <= n_err + 1;
        end
`endif
endmodule
