// Mode A video front end (pixel clock): packs the luma and chroma streams into 64-bit
// beats for the two dual-clock FIFOs, and frames them.
//
// FIFO entry (67 bits): [63:0] data (first sample in bits 7:0), [64] last row (the writer
// repeats the burst for the padding rows), [66:65] kind: 0 data, 1 header, 2 end of frame,
// 3 abort. Each FIFO carries, per frame: header, data ..., end of frame or abort.
// - Luma: one entry per 8 pixels, lines in raster order.
// - Chroma: per 8 chroma samples of a row one Cb entry, then one Cr entry.
// - Header data (`hdr`, both FIFOs): {8'd0, lim, ycc, disc, vpad[3:0], mbh[7:0], mbw[7:0],
//   pts[32:0]}.
//
// The two headers of a frame are pushed in the same clock or not at all, and a frame that
// was opened always gets its terminator (retried until the FIFO has room), so the two
// FIFOs always hold the same sequence of frames. A frame is not opened (and `ovf` pulses)
// if a FIFO is full or the previous frame's terminator is still waiting; a data entry
// that finds its FIFO full aborts the frame (`ovf`). i_abort aborts the frame in progress.
`default_nettype none
module fe_pack #(
	parameter integer BUG = 0          // bench self-test (sim/fe/run.py --bugs)
) (
	input  wire        clk,
	input  wire        rst,
	input  wire [63:0] hdr,
	input  wire        y_v,
	input  wire [7:0]  y,
	input  wire        y_sof, y_eol, y_lastrow,
	input  wire        c_v,
	input  wire [7:0]  c_cb, c_cr,
	input  wire        c_eol, c_lastrow,
	input  wire        i_abort,
	output wire        l_push,
	output wire [66:0] l_din,
	input  wire        l_full,
	output wire        c_push,
	output wire [66:0] c_din,
	input  wire        c_full,
	output reg         ovf = 1'b0      // a frame was lost here (one pulse per frame)
);
	localparam [1:0] K_DATA = 2'd0, K_HDR = 2'd1, K_EOF = 2'd2, K_ABORT = 2'd3;

	reg        live_l = 1'b0, live_c = 1'b0;     // taking samples
	reg        open_l = 1'b0, open_c = 1'b0;     // header pushed, terminator not yet
	reg        lw = 1'b0, cw = 1'b0;             // an entry waits in lk/ld, ck/cd
	reg  [1:0] lk, ck;
	reg        llr, clr_, lfin, cfin, ctwo;
	reg [63:0] ld, cd, cd2, lsr, sb, sr;
	reg  [2:0] lcnt = 3'd0, ccnt = 3'd0;

	wire hdr_w  = lw && lk == K_HDR;             // both headers wait (set together)
	wire hdr_ok = !l_full && !c_full;
	assign l_push = lw && (hdr_w ? hdr_ok : !l_full);
	assign c_push = cw && (hdr_w ? hdr_ok : !c_full);
	assign l_din  = {lk, llr, ld};
	assign c_din  = {ck, clr_, cd};
	// lost in this clock: a header pair or a data entry that found a FIFO full
	wire lost = (hdr_w && !hdr_ok) ||
	            (BUG != 7 && ((lw && lk == K_DATA && l_full) || (cw && ck == K_DATA && c_full)));
	wire kill = lost || i_abort || rst;
	wire [63:0] lsr_n = BUG == 6 ? {lsr[55:0], y} : {y, lsr[63:8]};
	wire [63:0] sb_n  = {c_cb, sb[63:8]};
	wire [63:0] sr_n  = {c_cr, sr[63:8]};
	wire        busy  = live_l || live_c || open_l || open_c || lw || cw;

	always @(posedge clk) begin
		ovf <= 1'b0;
		// ---- pushes
		if (l_push) begin
			lw <= 1'b0;
			if (lk == K_HDR) open_l <= 1'b1;
			if (lk == K_EOF || lk == K_ABORT) open_l <= 1'b0;
			if (lk == K_DATA && lfin) begin
				lw <= 1'b1; lk <= K_EOF;
			end
		end
		if (c_push) begin
			cw <= 1'b0;
			if (ck == K_HDR) open_c <= 1'b1;
			if (ck == K_EOF || ck == K_ABORT) open_c <= 1'b0;
			if (ck == K_DATA) begin
				if (ctwo) begin
					cw <= 1'b1; cd <= cd2; ctwo <= 1'b0;
				end else if (cfin) begin
					cw <= 1'b1; ck <= K_EOF;
				end
			end
		end
		// ---- samples
		if (y_v && live_l && !y_sof) begin
			lsr  <= lsr_n;
			lcnt <= lcnt + 3'd1;
			if (lcnt == 3'd7) begin
				lw <= 1'b1; lk <= K_DATA; ld <= lsr_n; llr <= y_lastrow;
				lfin <= y_eol && y_lastrow;
				if (y_eol && y_lastrow) live_l <= 1'b0;
			end
		end
		if (c_v && live_c) begin
			sb   <= sb_n;
			sr   <= sr_n;
			ccnt <= ccnt + 3'd1;
			if (ccnt == 3'd7) begin
				cw <= 1'b1; ck <= K_DATA; cd <= sb_n; cd2 <= sr_n; ctwo <= 1'b1; clr_ <= c_lastrow;
				cfin <= c_eol && c_lastrow;
				if (c_eol && c_lastrow) live_c <= 1'b0;
			end
		end
		// ---- abort / overflow: terminate what is open (or is being opened right now)
		if (kill) begin
			live_l <= 1'b0;
			live_c <= 1'b0;
			lw <= 1'b0;
			cw <= 1'b0;
			if ((open_l && !(l_push && lk == K_EOF)) || (l_push && lk == K_HDR)) begin
				lw <= 1'b1; lk <= K_ABORT;
			end
			if ((open_c && !(c_push && ck == K_EOF)) || (c_push && ck == K_HDR)) begin
				cw <= 1'b1; ck <= K_ABORT;
			end
			if (lost)
				ovf <= 1'b1;
		end
		// ---- start of a frame
		if (y_v && y_sof && !rst) begin
			if (busy || kill) begin
				// the previous frame is not through: this one is not opened; a frame
				// still in progress is cut
				if (busy || lost)
					ovf <= 1'b1;
				live_l <= 1'b0;
				live_c <= 1'b0;
				if (!kill) begin
					if (lw && lk == K_DATA) lw <= 1'b0;
					if (cw && ck == K_DATA) cw <= 1'b0;
					if (open_l && !(lw && lk != K_DATA)) begin
						lw <= 1'b1; lk <= K_ABORT;
					end
					if (open_c && !(cw && ck != K_DATA)) begin
						cw <= 1'b1; ck <= K_ABORT;
					end
				end
			end else begin
				live_l <= 1'b1;
				live_c <= 1'b1;
				lw <= 1'b1; lk <= K_HDR; ld <= hdr; llr <= 1'b0;
				cw <= 1'b1; ck <= K_HDR; cd <= hdr; clr_ <= 1'b0; ctwo <= 1'b0;
				lsr  <= BUG == 6 ? {56'd0, y} : {y, 56'd0};
				lcnt <= 3'd1;
				ccnt <= 3'd0;
			end
		end
		if (rst) begin
			open_l <= 1'b0; open_c <= 1'b0; lw <= 1'b0; cw <= 1'b0;
		end
	end
endmodule
`default_nettype wire
