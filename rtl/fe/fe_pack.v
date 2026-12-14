// Mode A video front end (pixel clock): packs the luma and chroma streams into 64-bit
// beats for the two dual-clock FIFOs, and frames them.
//
// FIFO entry (67 bits): [63:0] data (first sample in bits 7:0), [64] last row (the writer
// repeats the burst for the padding rows), [66:65] kind: 0 data, 1 header, 2 end of frame,
// 3 abort. Each FIFO carries, per frame: header, data ..., end of frame or abort.
// - Luma: one entry per 8 pixels, lines in raster order.
// - Chroma: per 8 chroma samples of a row one Cb entry, then one Cr entry.
// - Header data (`hdr`, in the chroma FIFO's header entry; every terminator's data is
//   don't-care): {6'd0, tag[1:0], lim, ycc, disc, vpad[3:0], mbh[7:0], mbw[7:0], pts[32:0]}.
//   The luma header carries only the tag (bits 57:56; the rest is don't-care). `tag` counts
//   the frames opened (mod 4); fe_inwr compares the two FIFOs' tags (fe_err[3]).
// Entries are pushed in the clock of the sample that completes them, straight from the
// shift registers (no entry registers): the luma FIFO's data input is the luma shift
// register; the chroma FIFO's is the header, the Cb shift register or, one clock later,
// the Cr shift register.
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
	reg        lt = 1'b0, ct = 1'b0;             // a terminator waits for room
	reg        lt_ab = 1'b0, ct_ab = 1'b0;       // ... and it is an abort
	reg        ctwo = 1'b0;                      // the Cr entry follows in this clock
	reg        c_lr, cfin;                       // of the Cb entry just pushed
	reg [55:0] lsr, sb;                          // the 7 samples before the current one
	reg [63:0] sr;
	reg  [2:0] lcnt = 3'd0, ccnt = 3'd0;
	reg  [1:0] tag = 2'd0;                       // frames opened, mod 4

	wire [63:0] lsr_n = BUG == 6 ? {lsr, y} : {y, lsr};
	wire [63:0] sb_n  = {c_cb, sb};
	// busy is a register (busy_r, below), set from the next values of the six flags it
	// ORs (timing: lt / ct -> busy -> hdr_w -> FIFO write enables and push muxes was the
	// largest group of cp20's worst clk_px paths)
	reg         busy_r = 1'b0;
	wire        busy  = busy_r;
	wire        sof   = y_v && y_sof && !rst;
	wire        hdr_w = sof && !busy && !i_abort;            // open a frame now
	wire        hdr_ok = !l_full && !c_full;
	// live_l && lcnt == 7 and live_c && ccnt == 7, registered from the next values (timing:
	// the data-entry decisions feed the FIFO write enables)
	reg         l7 = 1'b0, c7 = 1'b0;
	wire        l_data = y_v && l7 && !y_sof;
	wire        cb_data = c_v && c7;
	wire        c_data = cb_data || ctwo;
	assign l_push = hdr_w ? hdr_ok : l_data ? !l_full : lt && !l_full;
	assign c_push = hdr_w ? hdr_ok : c_data ? !c_full : ct && !c_full;
	assign l_din  = {hdr_w ? K_HDR : l_data ? K_DATA : {1'b1, lt_ab}, y_lastrow, lsr_n[63:58],
	                 hdr_w ? tag : lsr_n[57:56], lsr_n[55:0]};
	assign c_din  = {hdr_w ? K_HDR : c_data ? K_DATA : {1'b1, ct_ab}, ctwo ? c_lr : c_lastrow,
	                 hdr_w ? {hdr[63:58], tag, hdr[55:0]} : ctwo ? sr : sb_n};
	// lost in this clock: a header pair or a data entry that found a FIFO full
	wire lost = (hdr_w && !hdr_ok) || (BUG != 7 && ((l_data && l_full) || (c_data && c_full)));
	wire cut  = sof && busy;                                 // a frame starts inside a frame
	wire kill = lost || i_abort || rst || cut;
	// a frame start while a finished frame's terminator still waits leaves that terminator
	wire keep = cut && !lost && !i_abort;

	// next values of the frame flags (the same updates, in the same order, as before they
	// were split out for busy_r)
	reg live_l_n, live_c_n, open_l_n, open_c_n, lt_n, ct_n, lt_ab_n, ct_ab_n;
	always @(*) begin
		live_l_n = live_l; live_c_n = live_c; open_l_n = open_l; open_c_n = open_c;
		lt_n = lt; ct_n = ct; lt_ab_n = lt_ab; ct_ab_n = ct_ab;
		if (hdr_w && hdr_ok) begin
			live_l_n = 1'b1; live_c_n = 1'b1;
			open_l_n = 1'b1; open_c_n = 1'b1;
		end
		if (l_data && !l_full && y_eol && y_lastrow) begin       // last luma entry: end of frame next
			live_l_n = 1'b0;
			lt_n = 1'b1; lt_ab_n = 1'b0;
		end
		if (ctwo && !c_full && cfin) begin
			live_c_n = 1'b0;
			ct_n = 1'b1; ct_ab_n = 1'b0;
		end
		if (lt && l_push && !hdr_w && !l_data) begin
			lt_n = 1'b0; open_l_n = 1'b0;
		end
		if (ct && c_push && !hdr_w && !c_data) begin
			ct_n = 1'b0; open_c_n = 1'b0;
		end
		// ---- abort / overflow / restart: terminate what is open
		if (kill) begin
			live_l_n = 1'b0;
			live_c_n = 1'b0;
			if (open_l && !(lt && (!l_full || keep))) begin            // (a terminator going out now stands)
				lt_n = 1'b1; lt_ab_n = 1'b1; open_l_n = 1'b1;
			end
			if (open_c && !(ct && (!c_full || keep))) begin
				ct_n = 1'b1; ct_ab_n = 1'b1; open_c_n = 1'b1;
			end
		end
		if (rst) begin
			open_l_n = 1'b0; open_c_n = 1'b0; lt_n = 1'b0; ct_n = 1'b0;
		end
	end

	always @(posedge clk) begin
		ovf <= (lost || cut) && !rst;
		// ---- samples. The luma shift register and count run on every y_v: outside a
		// frame their content is never used, and hdr_w reloads the count (the 7 older
		// samples are shifted out before the first data entry), so no frame state is on
		// their enables (timing).
		if (y_v) begin
			lsr  <= lsr_n[63:8];
			lcnt <= hdr_w ? 3'd1 : lcnt + 3'd1;
		end
		if (c_v && live_c) begin
			sb   <= sb_n[63:8];
			sr   <= {c_cr, sr[63:8]};
			ccnt <= ccnt + 3'd1;
		end
		ctwo <= 1'b0;
		// ---- entries
		if (hdr_w && hdr_ok) begin
			tag    <= tag + 2'd1;
			ccnt   <= 3'd0;
		end
		if (cb_data && !c_full) begin
			ctwo <= 1'b1;
			c_lr <= c_lastrow;
			cfin <= c_eol && c_lastrow;
		end
		if (kill)
			ctwo   <= 1'b0;
		live_l <= live_l_n; live_c <= live_c_n;
		open_l <= open_l_n; open_c <= open_c_n;
		lt <= lt_n; ct <= ct_n; lt_ab <= lt_ab_n; ct_ab <= ct_ab_n;
		l7 <= live_l_n && (y_v ? !hdr_w && lcnt == 3'd6 : lcnt == 3'd7);
		c7 <= live_c_n && ((hdr_w && hdr_ok) ? 1'b0 : (c_v && live_c) ? ccnt == 3'd6 : ccnt == 3'd7);
		busy_r <= live_l_n || open_l_n || lt_n || (BUG != 22 && (live_c_n || open_c_n || ct_n));
	end
endmodule
`default_nettype wire
