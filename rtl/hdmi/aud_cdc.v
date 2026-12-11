// Decoded audio samples from the recovered pixel clock into sysclk: a small
// asynchronous FIFO (2^AW entries of distributed RAM, Gray pointers with
// two-flop synchronisers), so only the decoder stays in the pixel domain
// and the block building (aud_fifo) runs at 125 MHz. An audio sample packet
// can deliver up to 4 samples on consecutive clocks; the read side takes one
// per sysclk. Entry: {brk, fs_code, flags, R, L}; brk marks the first sample
// after a pixel-domain reset or a dropped sample (the block builder starts a
// new block flagged as a discontinuity). Overflow (cannot happen at
// <= 192 kHz) drops the sample and is counted. Pointers are never reset.
module aud_cdc #(
	parameter integer AW = 5
) (
	input  wire        wclk,
	input  wire        wrst,
	input  wire        wclr,
	input  wire        s_valid,
	input  wire [23:0] s_l,
	input  wire [23:0] s_r,
	input  wire [10:0] s_flags,
	input  wire [2:0]  fs_code,
	output reg  [11:0] ovf,         // samples dropped (saturating), wclk domain
	input  wire        rclk,
	output reg         m_valid,     // one-clock strobe per sample, rclk domain
	output reg  [62:0] m_data
);
	function [AW:0] g2b(input [AW:0] g);
		integer k;
		begin
			for (k = 0; k <= AW; k = k + 1)
				g2b[k] = ^(g >> k);
		end
	endfunction

	reg  [62:0] mem [0:(1 << AW)-1];
	reg  [AW:0] wptr = 0, wgray = 0, rptr = 0, rgray = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg2 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg2 = 0;
	reg  [AW:0] rptr_w = 0, wptr_r = 0;
	reg         brk = 1'b1;
	wire        full = (wptr - rptr_w) >= (1 << AW) - 1;   // one entry of margin (rptr_w registered)
	wire [AW:0] wnext = wptr + 1'b1;
	wire [AW:0] rnext = rptr + 1'b1;
	initial begin
		ovf = 0; m_valid = 1'b0;
	end

	always @(posedge wclk) begin
		rg1 <= rgray;
		rg2 <= rg1;
		rptr_w <= g2b(rg2);
		if (s_valid && !full) begin
			mem[wptr[AW-1:0]] <= {brk, fs_code, s_flags, s_r, s_l};
			wptr  <= wnext;
			wgray <= wnext ^ (wnext >> 1);
			brk   <= 1'b0;
		end else if (s_valid) begin
			brk <= 1'b1;
			if (ovf != 12'hfff) ovf <= ovf + 12'd1;
		end
		if (wrst) brk <= 1'b1;
		if (wclr) ovf <= 0;
	end

	always @(posedge rclk) begin
		wg1 <= wgray;
		wg2 <= wg1;
		wptr_r <= g2b(wg2);
		m_valid <= 1'b0;
		if (wptr_r != rptr) begin
			m_valid <= 1'b1;
			m_data  <= mem[rptr[AW-1:0]];
			rptr    <= rnext;
			rgray   <= rnext ^ (rnext >> 1);
		end
	end
endmodule
