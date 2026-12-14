// Synchronous first-word-fall-through FIFO for the capture path (Phase 5).
//
// The RAM read is registered and enabled (`dout <= mem[rptr]` under `fetch`), so Yosys maps
// deep/wide instances to block RAM with its output register as the FIFO head, and small
// ones to distributed RAM. The head (`dout`) is valid while `valid` is high; `pop` takes it.
// `level` counts the head as well. `clr` empties the FIFO (contents are not erased).
// Write while full is ignored (callers check `full`).
// BRAM = 1 forces block RAM (the head register is then the RAM's output latch; a read never
// meets a write to the same entry: `fetch` needs used != 0 and a full FIFO takes no write).
`default_nettype none
module cap_fifo #(
    parameter integer W  = 64,
    parameter integer AW = 5,         // 2^AW entries in the RAM (+1 in the head register)
    parameter integer BRAM = 0        // 1: block RAM even when small (area: no LUT-RAM)
) (
    input  wire          clk,
    input  wire          clr,
    input  wire          push,
    input  wire [W-1:0]  din,
    output wire          full,
    input  wire          pop,
    output reg  [W-1:0]  dout,
    output reg           valid = 1'b0,
    output wire [AW+1:0] level
);
    reg [AW:0]  wptr = 0, rptr = 0;
    wire [AW:0] used = wptr - rptr;               // entries in the RAM
    assign full  = used[AW];                      // == 2^AW
    assign level = {1'b0, used} + valid;
    wire fetch = (used != 0) && (!valid || pop);

    generate if (BRAM) begin : br
        (* ram_style = "block" *) reg [W-1:0] mem [0:(1<<AW)-1];
        always @(posedge clk)
            if (push && !full)
                mem[wptr[AW-1:0]] <= din;
        always @(posedge clk)
            if (fetch)
                dout <= mem[rptr[AW-1:0]];
    end else begin : ar
        reg [W-1:0] mem [0:(1<<AW)-1];
        always @(posedge clk)
            if (push && !full)
                mem[wptr[AW-1:0]] <= din;
        always @(posedge clk)
            if (fetch)
                dout <= mem[rptr[AW-1:0]];
    end endgenerate

    always @(posedge clk) begin
        if (clr) begin
            wptr  <= 0;
            rptr  <= 0;
            valid <= 1'b0;
        end else begin
            if (push && !full) wptr <= wptr + 1'b1;
            if (fetch) begin
                rptr  <= rptr + 1'b1;
                valid <= 1'b1;
            end else if (pop)
                valid <= 1'b0;
        end
    end
endmodule
`default_nettype wire
