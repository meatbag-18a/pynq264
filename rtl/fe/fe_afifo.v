// Dual-clock first-word-fall-through FIFO of the mode A video front end (pixel clock ->
// FCLK0). Gray pointers with two-flop synchronisers, as rtl/hdmi/aud_cdc.v; the RAM is
// written in wclk and read with a registered, enabled read in rclk, so yosys maps it to a
// simple-dual-port block RAM whose output register is the FIFO head.
//
// Write side: `full` is registered and conservative (it rises with one entry to spare, and
// lags the reader by the synchroniser); a push while `full` is ignored, the caller checks
// `full` in the same clock. Read side: `dout` is valid while `valid`; `pop` takes it.
//
// wrst (the RX reset: the pixel clock may stop or glitch): no writes, the Gray pointer is
// rebuilt from the binary one while the clock runs; the reader, while it sees wrst
// (`rflush`), drops the head and jumps to the write pointer, so nothing written before or
// during the reset is delivered afterwards. Pointers are never reset.
`default_nettype none
module fe_afifo #(
	parameter integer W  = 67,
	parameter integer AW = 9,
	parameter integer BUG = 0
) (
	input  wire         wclk,
	input  wire         wrst,
	input  wire         push,
	input  wire [W-1:0] din,
	output reg          full = 1'b0,
	input  wire         rclk,
	input  wire         pop,
	output reg  [W-1:0] dout,
	output reg          valid = 1'b0,
	output wire         more,           // another entry is behind the head
	output wire         rflush          // wrst as seen in rclk
);
	function [AW:0] g2b(input [AW:0] g);
		integer k;
		begin
			for (k = 0; k <= AW; k = k + 1)
				g2b[k] = ^(g >> k);
		end
	endfunction

	reg  [W-1:0] mem [0:(1 << AW)-1];
	reg  [AW:0] wptr = 0, wgray = 0, rptr = 0, rgray = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg2 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg2 = 0;
	reg  [AW:0] rptr_w = 0;

	localparam integer LIM = BUG == 8 ? (1 << AW) + 2 : (1 << AW) - 1;
	wire        wr      = push && !full && !wrst;
	wire [AW:0] wused   = wptr - rptr_w;
	wire [AW:0] wnext   = wptr + 1'b1;
	// full <= (wused + wr) >= LIM, mod 2^(AW+1). Both outcomes come from registers only and
	// wr picks one at the end (timing: push -> wused + wr -> compare -> full was cp25's
	// worst clk_px path). `!&wused` keeps the wrap of wused + 1, so it is the same function.
	wire        full_nw = wused >= LIM;
	wire        full_w  = wused >= LIM - 1 && !(&wused);
	always @(posedge wclk) begin
		rg1    <= rgray;
		rg2    <= rg1;
		rptr_w <= g2b(rg2);
		full   <= wr ? full_w : full_nw;
		if (wr)
			mem[wptr[AW-1:0]] <= din;
		if (wrst)
			wgray <= wptr ^ (wptr >> 1);
		else if (wr) begin
			wptr  <= wnext;
			wgray <= wnext ^ (wnext >> 1);
		end
	end

	sync_bits srst (.clk(rclk), .d(wrst), .q(rflush));
	assign more = wg2 != rgray;                  // (Gray codes are equal when the pointers are)
	wire        fetch = more && (!valid || pop) && !rflush;
	wire [AW:0] rnext = rptr + 1'b1;
	always @(posedge rclk)
		if (fetch)
			dout <= mem[rptr[AW-1:0]];
	always @(posedge rclk) begin
		wg1    <= wgray;
		wg2    <= wg1;
		if (rflush) begin
			if (BUG != 9) begin
				rptr  <= g2b(wg2);
				rgray <= wg2;
			end
			valid <= 1'b0;
		end else if (fetch) begin
			rptr  <= rnext;
			rgray <= rnext ^ (rnext >> 1);
			valid <= 1'b1;
		end else if (pop)
			valid <= 1'b0;
	end
endmodule
`default_nettype wire
