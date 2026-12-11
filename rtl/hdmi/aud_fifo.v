// Audio FIFO with a PTS per block (Phase 4; drained by Phase 5's AXI writer).
//
// Write side: `wclk`; in hdmi_audio that is sysclk, fed by hdmi_island_dec's
// sample stream through aud_cdc (pixel clock -> sysclk), with fs_code and a
// break marker per sample. There is no ready signal: the decoder (and so
// the repeater) is never held back. A sample that does not fit is dropped
// and counted.
// Read side: any clock (`rclk`; sysclk in hdmi_passthrough_top, the AXI clock
// in Phase 5), a first-word-fall-through stream (m_valid/m_data/m_ready).
//
// Stream format, 64-bit words (one word = one DDR beat on a 64-bit HP port):
//   block header  [63] 1, [62:56] block sequence number (wraps),
//                 [55:40] samples dropped since the previous header
//                 (saturating), [39] 0, [38] discontinuity (samples were
//                 dropped, or the write side was reset, before this block),
//                 [37] first sample carries the IEC 60958 B flag (block
//                 aligned to a channel-status block), [36] 0,
//                 [35:33] fs_code (CEA-861 SF) of every sample in the block,
//                 [32:0] 90 kHz PTS of the block's first sample.
//   sample        [63] 0, [62:59] 0, [58:48] aud_flags (hdmi_island_dec:
//                 B, V/U/C/parity L, V/U/C/parity R, flat, ECC), [47:24] R,
//                 [23:0] L.
// A header precedes every block. Blocks hold BLK samples (192 = one IEC
// 60958 channel-status block: 4 ms at 48 kHz, so the PS handles 250 blocks
// per second, and at a source with regular B flags every block is aligned
// once the first one is). A block ends early, and the next one starts with
// a new header and PTS, when a sample is dropped, fs_code changes or the
// write side is reset; the reader takes the block length from the next
// header.
//
// The PTS in a header is `pts` (sysclk PTS in hdmi_audio) when the block's
// first sample leaves the input skid buffer: under 0.2 us after the decoder
// emitted it (aud_cdc + skid), against an 11.1 us PTS tick.
//
// CDC: binary/Gray pointers, each Gray pointer synchronised with two flops
// into the other domain. The pointers are never reset (they start at 0 at
// configuration), so neither side's reset can desynchronise them: `wrst`
// (and a sample's break marker) only end the current block. `rflush` (read side) discards everything
// written so far by moving the read pointer to the synchronised write
// pointer; the reader must then skip to the next header.
//
// Capacity: 2^AW - 3 to 2^AW words in the RAM (the registered fill level and
// room flags keep up to three words of margin) plus 2 in the read-side buffer.
// Throughput: write one word per clock; the skid buffer absorbs the decoder's
// bursts (up to 4 samples on consecutive clocks) plus the header cycle.
// Read: at least one word every two clocks.
module aud_fifo #(
	parameter integer AW  = 10,     // 2^AW words (1024 x 64 = 2 RAMB36)
	parameter integer BLK = 192
) (
	// write side (pixel clock)
	input  wire          wclk,
	input  wire          wrst,
	input  wire          wclr,      // clear the write-side counters
	input  wire          s_valid,
	input  wire [23:0]   s_l,
	input  wire [23:0]   s_r,
	input  wire [10:0]   s_flags,
	input  wire [2:0]    fs_code,
	input  wire          s_brk,     // this sample starts a new block, flagged discontinuous
	input  wire [32:0]   pts,
	output reg  [31:0]   ovf,       // samples dropped (wraps)
	output reg  [31:0]   blocks,    // headers written (wraps)
	output reg  [AW:0]   wlevel,    // fill seen from the write side (>= true fill)
	output reg  [AW:0]   wmax,      // high-water mark of wlevel
	// read side
	input  wire          rclk,
	input  wire          rflush,
	output wire          m_valid,
	output wire [63:0]   m_data,
	input  wire          m_ready,
	output reg  [AW:0]   rlevel     // fill seen from the read side (<= true fill)
);
	localparam integer DEPTH = 1 << AW;

	function [AW:0] g2b(input [AW:0] g);
		integer k;
		begin
			for (k = 0; k <= AW; k = k + 1)
				g2b[k] = ^(g >> k);
		end
	endfunction

	reg [63:0] mem [0:DEPTH-1];

	// ------------------------------------------------ write side
	// skid buffer (distributed RAM)
	reg  [62:0] sk [0:7];                        // {brk, fs_code, flags, R, L}
	reg  [3:0]  sk_w = 4'd0, sk_r = 4'd0;
	wire        sk_empty = sk_w == sk_r;
	wire        sk_full  = (sk_w - sk_r) == 4'd8;
	wire [62:0] head = sk[sk_r[2:0]];
	wire [2:0]  head_fs  = head[61:59];
	wire        head_brk = head[62];
	always @(posedge wclk)
		if (s_valid && !sk_full)
			sk[sk_w[2:0]] <= {s_brk, fs_code, s_flags, s_r, s_l};

	reg  [AW:0] wptr = 0, wgray = 0;
	reg  [AW:0] rptr = 0, rptr_g = 0;            // read side, declared here for the sync
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg2 = 0;
	reg  [AW:0] rptr_w = 0;                      // read pointer seen by the write side
	reg         we = 1'b0;
	reg  [63:0] wdata;
	// Fill level registered (timing), and room flags from it: used_r lags the
	// true fill by up to 3 words (pointer update, pending write, the decision
	// in between), so the flags keep that margin.
	reg  [AW:0] used_r = 0;
	reg         room1 = 1'b1, room2 = 1'b1;

	reg         in_blk = 1'b0;
	reg  [7:0]  bcnt = 8'd0;
	reg  [2:0]  cur_fs = 3'd0;
	reg         disc = 1'b1;
	reg  [15:0] dropped = 16'd0;
	reg  [6:0]  seq = 7'd0;
	reg  [1:0]  nd;                              // samples dropped this clock
	reg         hdr;                             // header written this clock
	reg  [1:0]  nd_r = 2'd0;
	reg         hdr_r = 1'b0;
	wire        drop_in = s_valid && sk_full;

	initial begin
		ovf = 0; blocks = 0; wlevel = 0; wmax = 0;
	end

	always @(posedge wclk) begin
		rg1    <= rptr_g;
		rg2    <= rg1;
		rptr_w <= g2b(rg2);
		used_r <= wptr - rptr_w;
		wlevel <= used_r;
		room1  <= used_r <= DEPTH - 4;
		room2  <= used_r <= DEPTH - 5;
		if (wlevel > wmax)
			wmax <= wlevel;
		we <= 1'b0;
		nd  = 2'd0;
		hdr = 1'b0;
		if (s_valid && !sk_full)
			sk_w <= sk_w + 4'd1;
		if (wrst) begin
			sk_r   <= sk_w + (s_valid && !sk_full);  // flush the skid buffer
			in_blk <= 1'b0;
			disc   <= 1'b1;
		end else if (!sk_empty && nd_r == 2'd0 && !hdr_r) begin
			// (one clock pause after a header or a drop: dropped/disc are updated
			// from registered strobes, so the next header sees them)
			// new block: none open, or (once the header's first sample is in)
			// an fs change or a break marker
			if (!in_blk || (bcnt != 8'd0 && (head_fs != cur_fs || head_brk))) begin
				// header first, and only if its first sample fits too
				if (room2) begin
					we      <= 1'b1;
					wdata   <= {1'b1, seq, dropped, 1'b0, disc | head_brk, head[48], 1'b0, head_fs, pts};
					seq     <= seq + 7'd1;
					hdr      = 1'b1;
					cur_fs  <= head_fs;
					in_blk  <= 1'b1;
					bcnt    <= 8'd0;
				end else begin
					sk_r    <= sk_r + 4'd1;
					nd       = nd + 2'd1;
				end
			end else if (room1) begin
				we     <= 1'b1;
				wdata  <= {5'd0, head[58:0]};
				sk_r   <= sk_r + 4'd1;
				bcnt   <= bcnt + 8'd1;
				if (bcnt == BLK - 1)
					in_blk <= 1'b0;
			end else begin
				sk_r    <= sk_r + 4'd1;
				in_blk  <= 1'b0;
				nd       = nd + 2'd1;
			end
		end
		if (drop_in)                                 // skid overflow: cannot happen at the
			nd = nd + 2'd1;                          // decoder's rate, counted anyway
		nd_r <= nd;                                  // statistics one clock later (timing)
		hdr_r <= hdr;
		ovf    <= ovf + nd_r;
		blocks <= blocks + hdr_r;
		// drop bookkeeping from the registered strobes (timing)
		if (hdr_r) begin
			dropped <= {14'd0, nd_r};             // drops after that header's first sample
			disc    <= nd_r != 2'd0;
		end else if (nd_r != 2'd0) begin
			dropped <= (dropped > 16'hfffd) ? 16'hffff : dropped + nd_r;
			disc    <= 1'b1;
		end
		if (wrst)
			disc <= 1'b1;
		if (wclr) begin
			ovf  <= 0;
			blocks <= 0;
			wmax <= 0;
		end
	end

	// RAM write one clock after the decision (registered we/wdata)
	always @(posedge wclk) begin
		if (we) begin
			mem[wptr[AW-1:0]] <= wdata;
			wptr  <= wptr + 1'b1;
			wgray <= (wptr + 1'b1) ^ ((wptr + 1'b1) >> 1);
		end
	end

	// ------------------------------------------------ read side
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg1 = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] wg2 = 0;
	reg  [AW:0] wptr_r = 0;
	reg  [63:0] q, b0, b1;
	reg  [1:0]  occ = 2'd0;
	reg         inflight = 1'b0;
	wire        has = wptr_r != rptr;
	wire        re  = has && ({1'b0, occ} + inflight < 3'd2) && !rflush;
	wire        pop = m_valid && m_ready;
	assign m_valid = occ != 2'd0;
	assign m_data  = b0;
	initial rlevel = 0;

	always @(posedge rclk)
		if (re)
			q <= mem[rptr[AW-1:0]];

	always @(posedge rclk) begin
		wg1    <= wgray;
		wg2    <= wg1;
		wptr_r <= g2b(wg2);
		rlevel <= wptr_r - rptr;
		inflight <= re;
		if (re) begin
			rptr   <= rptr + 1'b1;
			rptr_g <= (rptr + 1'b1) ^ ((rptr + 1'b1) >> 1);
		end
		if (rflush) begin
			rptr     <= wptr_r;
			rptr_g   <= wptr_r ^ (wptr_r >> 1);
			occ      <= 2'd0;
			inflight <= 1'b0;
		end else begin
			if (pop && inflight) begin
				if (occ == 2'd1) b0 <= q;
				else begin b0 <= b1; b1 <= q; end
			end else if (pop) begin
				b0  <= b1;
				occ <= occ - 2'd1;
			end else if (inflight) begin
				if (occ == 2'd0) b0 <= q; else b1 <= q;
				occ <= occ + 2'd1;
			end
		end
	end
endmodule
