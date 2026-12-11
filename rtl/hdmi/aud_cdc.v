// Decoded audio samples from the recovered pixel clock into sysclk: a small
// asynchronous FIFO (2^AW entries of distributed RAM, Gray pointers with
// two-flop synchronisers), so only the decoder stays in the pixel domain
// and the block building (aud_fifo) runs at 125 MHz. An audio sample packet
// can deliver up to 4 samples on consecutive clocks; the read side takes one
// per sysclk. Entry: {brk, fs_code, flags, R, L}; brk marks the first sample
// after a pixel-domain reset or a dropped sample (the block builder starts a
// new block flagged as a discontinuity). Pointers are never reset.
//
// Steady state never drops: the reader (125 MHz) takes a sample per clock
// and the decoder emits at most 4 per 32 pixel clocks. `ovf` counts samples
// dropped because the FIFO was full, which therefore means a fault.
// (Board run 2026-12-11: `full` was computed from the pointer difference at
// 32 bits, so for a few clocks after every write-pointer wrap the FIFO looked
// full; samples arriving then, i.e. the 2nd-4th sample of a packet, were
// dropped: 576 at 640x480, where packets carry two samples.)
//
// Clock changes (wrst: the RX reset, asserted while the MMCM is reprogrammed
// or unlocked, when the pixel clock may stop or glitch): no writes; the Gray
// write pointer is rebuilt from the binary one while the clock runs (a runt
// edge can leave them inconsistent), and the reader, while it sees wrst,
// does not read but jumps to the write pointer, so it never delivers stale
// or corrupted entries. Entries skipped that way (written before the reset
// and not yet read, normally none: the reader drains within a few clocks)
// are counted in `skip` (rclk domain), separately from `ovf`; the first
// sample after the reset carries brk.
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
	output reg  [11:0] ovf,         // samples dropped, FIFO full (saturating), wclk domain
	input  wire        rclk,
	input  wire        rclr,
	output reg         m_valid,     // one-clock strobe per sample, rclk domain
	output reg  [62:0] m_data,
	output reg  [11:0] skip         // entries skipped at a pixel-domain reset (saturating), rclk domain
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
	// fill level in AW+1 bits (modulo the pointer range), and `full` registered
	// (timing: wptr -> compare -> LUTRAM write enable missed the pixel clock in
	// hdmi_capture_top): two entries of margin, one for the registered rptr_w,
	// one for the write that can happen while `full` is being registered
	wire [AW:0] wused = wptr - rptr_w;
	wire [AW:0] wused_n = wused + (s_valid && !full && !wrst);
	reg         full  = 1'b0;
	wire [AW:0] wnext = wptr + 1'b1;
	wire [AW:0] rnext = rptr + 1'b1;
	wire [AW:0] rgap  = wptr_r - rptr;
	initial begin
		ovf = 0; m_valid = 1'b0; skip = 0;
	end

	always @(posedge wclk) begin
		rg1 <= rgray;
		rg2 <= rg1;
		rptr_w <= g2b(rg2);
		full   <= wused_n >= (1 << AW) - 1;
		if (wrst) begin
			brk   <= 1'b1;
			wgray <= wptr ^ (wptr >> 1);
		end else if (s_valid && !full) begin
			mem[wptr[AW-1:0]] <= {brk, fs_code, s_flags, s_r, s_l};
			wptr  <= wnext;
			wgray <= wnext ^ (wnext >> 1);
			brk   <= 1'b0;
		end else if (s_valid) begin
			brk <= 1'b1;
			if (ovf != 12'hfff) ovf <= ovf + 12'd1;
		end
		if (wclr) ovf <= 0;
	end

	// wrst into rclk (asynchronous assertion while wclk may be stopped)
	wire wrst_r;
	sync_bits srst (.clk(rclk), .d(wrst), .q(wrst_r));
	always @(posedge rclk) begin
		wg1 <= wgray;
		wg2 <= wg1;
		wptr_r <= g2b(wg2);
		m_valid <= 1'b0;
		if (wrst_r) begin
			if (rgap != 0) begin
				rptr  <= wptr_r;
				rgray <= wptr_r ^ (wptr_r >> 1);
				skip  <= ({1'b0, skip} + rgap > 13'hfff) ? 12'hfff : skip + rgap;
			end
		end else if (rgap != 0) begin
			m_valid <= 1'b1;
			m_data  <= mem[rptr[AW-1:0]];
			rptr    <= rnext;
			rgray   <= rnext ^ (rnext >> 1);
		end
		if (rclr) skip <= 0;
	end
endmodule
