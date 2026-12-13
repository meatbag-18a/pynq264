// Mode A video front end, input-frame writer (FCLK0): reads the luma and chroma FIFOs
// (entry format: fe_pack.v), writes each frame MB-tiled into one of NBUF = 3 input buffers
// in DDR through an AXI3 64-bit write master, and hands complete frames to the encoder
// half (docs/frontend-interface.md).
//
// Layout (docs/h264-core.md D8 / 4.1): MB n of the frame at buffer + 384 n; in it luma row
// r at 16 r (16 B), Cb row r at 256 + 8 r, Cr row r at 320 + 8 r (8 B each). A luma line
// becomes one 2-beat burst per MB, a chroma row one 1-beat burst per MB and component.
// Bursts are aligned to their size and never cross 4 KiB. Entries of the last picture row
// (flag [64]) are written vpad + 1 (chroma: vpad / 2 + 1) times, 16 B (8 B) apart, as
// 1-beat bursts: the entry stays at the FIFO head until its last copy. Those bursts queue
// up in the FIFOs and drain in the vertical blanking.
//
// No data registers: W data is the head of the luma or the chroma FIFO (its block RAM
// output register). A luma burst is issued when both of its entries are in the FIFO.
// One address register per stream holds the address of its next burst and is stepped at
// each issue (+384 to the next MB, a per-frame constant back to the start of the next
// line, ...). Address = {hi, 22 bits}: the registers are 23 bits wide and start at
// in_base[21:0], so `hi` (in_base[31:22] + buffer) only needs + 1 when bit 22 is set.
//
// AXI: one ID, up to MAXO bursts outstanding, one burst's W beats at a time; AW and the
// first W beat can follow the previous burst's last beat without a gap when the other
// stream is next. A burst that has been issued is always completed: if its data does not
// come (frame cut, video reset, error), the missing beats are sent with whatever is on
// the bus (the frame is not handed over).
//
// Frames: with both FIFO heads on a header the frame is opened: with a free buffer (and
// `en`) it is written, otherwise dropped (drop_pulse if enabled) by discarding entries up
// to the terminators. A written frame is handed over (frm_*) after both end-of-frame
// entries and all B responses, if nothing went wrong; otherwise its buffer is freed and
// the next handed-over frame carries frm_flags[0]. `vflush` (video reset) ends the frame
// in progress the same way. en = 0: the frame in progress is cut, the hand-off queue is
// emptied, all three buffers are free and the error flags are cleared.
// The frame header is taken from the chroma FIFO's header entry; the luma header only
// carries the frame tag (fe_pack.v), which must match the chroma header's.
`default_nettype none
module fe_inwr #(
	parameter [31:0]  STRIDE = 32'h0040_0000,     // must be 4 MiB (address split above)
	parameter integer MAXO   = 8,
	parameter integer BUG    = 0
) (
	input  wire        clk,
	input  wire        en,
	input  wire        vflush,       // the FIFOs are being flushed (video reset)
	input  wire [31:0] in_base,
	// FIFO read sides
	input  wire        l_valid,
	input  wire        l_more,
	input  wire [66:0] l_dout,
	output wire        l_pop,
	input  wire        c_valid,
	input  wire [66:0] c_dout,
	output wire        c_pop,
	// AXI3 write master
	output reg  [31:0] hp_awaddr,
	output reg  [3:0]  hp_awlen,
	output reg         hp_awvalid = 1'b0,
	input  wire        hp_awready,
	output wire [63:0] hp_wdata,
	output wire [7:0]  hp_wstrb,
	output wire        hp_wlast,
	output wire        hp_wvalid,
	input  wire        hp_wready,
	input  wire [1:0]  hp_bresp,
	input  wire        hp_bvalid,
	output wire        hp_bready,
	// hand-off
	input  wire        rel_valid,
	input  wire [1:0]  rel_buf,
	output wire        frm_valid,
	input  wire        frm_ready,
	output wire [1:0]  frm_buf,
	output wire [32:0] frm_pts,
	output wire [7:0]  frm_mbw, frm_mbh,
	output wire [7:0]  frm_flags,
	output reg         drop_pulse = 1'b0,
	output reg         err_axi = 1'b0,
	output reg         err_frame = 1'b0
);
	localparam [1:0] K_DATA = 2'd0, K_HDR = 2'd1, K_EOF = 2'd2, K_ABORT = 2'd3;
	localparam [1:0] F_IDLE = 2'd0, F_WRITE = 2'd1, F_DROP = 2'd2;

	wire [1:0]  lkind = l_dout[66:65];
	wire [1:0]  ckind = c_dout[66:65];
	wire        l_lr = l_dout[64], c_lr = c_dout[64];
	wire        l_isd = l_valid && lkind == K_DATA;
	wire        c_isd = c_valid && ckind == K_DATA;

	reg  [1:0]  fst = F_IDLE;
	reg         kill = 1'b0;             // the frame being written will not be handed over
	reg         l_done = 1'b0, c_done = 1'b0, l_ok = 1'b0, c_ok = 1'b0;
	reg  [2:0]  b_free = 3'b111;         // buffer is free
	reg  [2:0]  b_enc = 3'b000;          // buffer belongs to the encoder half
	reg  [1:0]  cur = 2'd0;
	reg         pend_disc = 1'b1;
	// of the frame being written
	reg  [7:0]  h_mbw1;                  // width in MBs - 1
	reg  [3:0]  h_vpad;
	reg  [9:0]  hi0, hi1;                // address bits 31:22, and + 1
	reg  [16:0] lwrap, cwrap;            // steps from a line's last burst to the next line's first

	// ---------------- stream state
	reg         l_half = 1'b0, l_complete = 1'b0, l_bad = 1'b0;
	reg  [22:0] la;                      // address of the next luma burst
	reg  [3:0]  l_rep;                   // copies of the head entry already issued (last row)
	reg  [7:0]  l_mbx, l_mby;            // MBs left in the line / MB rows left (count down)
	reg         l_eol = 1'b0;            // l_mbx == 0: the line's last MB
	reg  [3:0]  l_sub;
	reg         c_sel = 1'b0, c_complete = 1'b0, c_bad = 1'b0;
	reg  [22:0] ca;
	reg  [2:0]  c_rep;
	reg  [7:0]  c_mbx, c_mby;
	reg         c_eol = 1'b0;
	reg  [2:0]  c_sub;
	wire [2:0]  vp2 = h_vpad[3:1];

	// ---------------- W engine: one burst at a time
	reg         w_act = 1'b0;            // a burst's beats are being sent
	reg         w_ch;                    // 0 luma, 1 chroma
	reg         w_two;                   // one more beat after the current one
	reg         w_keep;                  // the entry stays at the head (a further copy follows)
	reg         w_dummy = 1'b0;          // send the rest without data
	reg  [3:0]  outst = 4'd0;
	reg         prio_c = 1'b0;
	wire        w_isd  = w_ch ? c_isd : l_isd;
	wire        w_fill = w_dummy || kill || (w_ch ? c_valid : l_valid) && !w_isd;   // data will not come
	assign hp_wvalid = w_act && (w_isd || w_fill);
	assign hp_wdata  = w_ch ? c_dout[63:0] : l_dout[63:0];
	assign hp_wstrb  = 8'hff;
	assign hp_wlast  = !w_two;
	assign hp_bready = 1'b1;
	wire        w_beat = hp_wvalid && hp_wready;
	wire        w_take = w_beat && !w_fill && !w_keep;           // the beat takes the head entry
	wire        w_end  = w_beat && !w_two;
	wire        axi_idle = outst == 4'd0 && !hp_awvalid && !w_act;

	// ---------------- issue
	wire        writing = fst == F_WRITE && !kill;
	wire        aw_free = !hp_awvalid || hp_awready;
	wire        slot    = aw_free && outst < MAXO;
	// a stream may be issued while its own burst is not on the W channel (its head then is
	// the next entry); the other stream, or a further copy of an entry that stays at the
	// head, may follow in the clock of the last beat
	wire        l_rdy = writing && !l_done && !l_complete && l_isd && (l_lr || l_more);
	wire        c_rdy = writing && !c_done && !c_complete && c_isd;
	wire        l_can = l_rdy && slot && (!w_act || (w_end && (w_ch || w_keep)));
	wire        c_can = c_rdy && slot && (!w_act || (w_end && (!w_ch || w_keep)));
	wire        iss_l = l_can && (!c_can || !prio_c);
	wire        iss_c = c_can && !iss_l;
	wire        l_last_copy = !l_lr || BUG == 10 || l_rep == h_vpad;
	wire        c_last_copy = !c_lr || BUG == 10 || c_rep == vp2;
	// address steps (sign-extended): to the next burst of the stream
	// the last-row steps depend only on vpad; only their middle bits vary, and those are
	// registered per frame (set at the frame open, off the issue path):
	//   8 - 16 v   = {9 x (v != 0), (16 - v) mod 16, 4'b1000}
	//   376 - 16 v = {23 - v (5 bits), 4'b1000};  64 - 8 w = {8 - w (4 bits), 3'b000};
	//   320 - 8 w  = {40 - w (6 bits), 3'b000}   (w = vpad / 2)
	reg         t_nz;
	reg  [3:0]  t_nv, t_8w;
	reg  [4:0]  t_23v;
	reg  [5:0]  t_40w;
	wire [16:0] l_lst0 = {{9{t_nz}}, t_nv, 4'b1000};
	wire [16:0] l_lst1 = {8'd0, t_23v, 4'b1000};
	wire [16:0] c_lst0 = {10'd0, t_8w, 3'b000};
	wire [16:0] c_lst1 = {8'd0, t_40w, 3'b000};
	reg  [16:0] l_step, c_step;
	always @(*) begin
		if (!l_lr)                                               // 2-beat burst, one MB of a line
			l_step = !l_eol ? 17'd384 : l_sub == 4'd15 ? 17'd144 : lwrap;
		else if (!l_last_copy)
			l_step = 17'd16;
		else if (!l_half)                                        // to the second beat's first copy
			l_step = l_lst0;                                     // 8 - 16 vpad
		else
			l_step = l_lst1;                                     // 376 - 16 vpad
		if (!c_lr)
			c_step = !c_sel ? (BUG == 11 ? 17'd56 : 17'd64) : !c_eol ? (BUG == 11 ? 17'd328 : 17'd320) :
			         c_sub == 3'd7 ? 17'd264 : cwrap;
		else if (!c_last_copy)
			c_step = 17'd8;
		else if (!c_sel)
			c_step = c_lst0;                                     // 64 - 8 (vpad / 2)
		else
			c_step = c_lst1;                                     // 320 - 8 (vpad / 2)
	end

	// ---------------- pops
	wire l_hdr = l_valid && lkind == K_HDR;
	wire c_hdr = c_valid && ckind == K_HDR;
	// the two headers of a frame carry the same tag (fe_pack); if they differ the FIFOs are
	// out of step (should never happen): err_frame, nothing is written, and the header of
	// the stream that is behind (luma if they are two apart) is dropped with its frame
	wire [1:0] tag_d  = c_dout[57:56] - l_dout[57:56];
	wire       tag_eq = tag_d == 2'd0 || BUG == 19;
	wire       l_behind = tag_d != 2'd3;
	wire both_hdr = fst == F_IDLE && l_hdr && c_hdr;
	wire open  = both_hdr && tag_eq;
	wire l_term = l_valid && (lkind == K_EOF || lkind == K_ABORT);
	wire c_term = c_valid && (ckind == K_EOF || ckind == K_ABORT);
	wire l_busy = w_act && !w_ch;                                // the luma head belongs to a burst
	wire c_busy = w_act && w_ch;
	// data that will not be written: after a kill, or beyond the last row
	wire l_dis  = fst == F_WRITE && !l_done && l_isd && (kill || l_complete) && !l_busy;
	wire c_dis  = fst == F_WRITE && !c_done && c_isd && (kill || c_complete) && !c_busy;
	wire l_end  = fst == F_WRITE && !l_done && l_term && !l_busy;
	wire c_end  = fst == F_WRITE && !c_done && c_term && !c_busy;
	wire l_idle_pop = fst == F_IDLE && l_valid && (lkind != K_HDR || c_hdr && (tag_eq || l_behind));
	wire c_idle_pop = fst == F_IDLE && c_valid && (ckind != K_HDR || l_hdr && (tag_eq || !l_behind));
	wire l_drop_pop = fst == F_DROP && !l_done && l_valid && lkind != K_HDR;
	wire c_drop_pop = fst == F_DROP && !c_done && c_valid && ckind != K_HDR;
	assign l_pop = (w_take && !w_ch) || l_dis || l_end || l_idle_pop || l_drop_pop;
	assign c_pop = (w_take && w_ch) || c_dis || c_end || c_idle_pop || c_drop_pop;
	wire l_took = w_take && !w_ch;                               // a luma entry was written
	wire c_took = w_take && w_ch;

	// first free buffer
	wire        any_free = b_free != 3'b000;
	wire [1:0]  first_free = b_free[0] ? 2'd0 : b_free[1] ? 2'd1 : 2'd2;
	wire [7:0]  hd_mbw = c_dout[40:33];
	wire [7:0]  hd_mbw1 = hd_mbw - 8'd1, hd_mbh1 = c_dout[48:41] - 8'd1;
	wire [16:0] hd_rowbytes = {1'b0, hd_mbw, 8'd0} + {2'b0, hd_mbw, 7'd0};

	// hand-off queue (at most three frames wait): written when the frame is opened, made
	// visible when it is complete; the head is read straight from the LUT RAM
	reg  [53:0] q_mem [0:3];
	reg  [2:0]  q_w = 3'd0, q_r = 3'd0;
	wire [53:0] q_head = q_mem[q_r[1:0]];
	assign frm_valid = q_w != q_r;
	assign frm_buf   = q_head[53:52];
	assign frm_flags = {5'd0, q_head[51:49]};
	assign frm_mbh   = q_head[48:41];
	assign frm_mbw   = q_head[40:33];
	assign frm_pts   = q_head[32:0];
	wire        frame_end = fst == F_WRITE && l_done && c_done && (axi_idle || BUG == 12);
	wire        good = l_ok && c_ok && !kill && en;

	always @(posedge clk) begin
		drop_pulse <= 1'b0;

		// ---- AXI
		if (hp_awvalid && hp_awready)
			hp_awvalid <= 1'b0;
		if (w_beat) begin
			if (w_two)
				w_two <= 1'b0;
			else begin
				w_act   <= 1'b0;
				w_dummy <= 1'b0;
			end
			if (w_fill)
				w_dummy <= w_two;                // once without data, the rest too
		end
		if (iss_l) begin
			hp_awvalid <= 1'b1;
			hp_awaddr  <= {la[22] ? hi1 : hi0, la[21:0]};
			hp_awlen   <= {3'd0, !l_lr};
			w_act  <= 1'b1;
			w_ch   <= 1'b0;
			w_two  <= !l_lr;
			w_keep <= !l_last_copy;
			w_dummy <= 1'b0;
			prio_c <= 1'b1;
			la     <= la + {{6{l_step[16]}}, l_step};
			l_rep  <= l_last_copy ? 4'd0 : l_rep + 4'd1;
		end
		if (iss_c) begin
			hp_awvalid <= 1'b1;
			hp_awaddr  <= {ca[22] ? hi1 : hi0, ca[21:0]};
			hp_awlen   <= 4'd0;
			w_act  <= 1'b1;
			w_ch   <= 1'b1;
			w_two  <= 1'b0;
			w_keep <= !c_last_copy;
			w_dummy <= 1'b0;
			prio_c <= 1'b0;
			ca     <= ca + {{6{c_step[16]}}, c_step};
			c_rep  <= c_last_copy ? 3'd0 : c_rep + 3'd1;
		end
		outst <= outst + (iss_l || iss_c) - hp_bvalid;
		if (hp_bvalid && hp_bresp != 2'b00) begin
			err_axi <= 1'b1;
			kill    <= 1'b1;
		end

		// ---- luma entries written
		if (l_took) begin
			l_half <= ~l_half;
			if (l_half) begin
				if (!l_eol) begin
					l_mbx <= l_mbx - 8'd1;
					l_eol <= l_mbx == 8'd1;
				end else begin
					l_mbx <= h_mbw1;
					l_eol <= h_mbw1 == 8'd0;
					if (l_lr) begin
						l_complete <= 1'b1;
						if (l_mby != 8'd0 || l_sub != 4'd15 - h_vpad)
							l_bad <= 1'b1;
					end else if (l_sub == 4'd15) begin
						l_sub <= 4'd0;
						l_mby <= l_mby - 8'd1;
						if (l_mby == 8'd0)
							l_bad <= 1'b1;
					end else
						l_sub <= l_sub + 4'd1;
				end
			end
		end
		if (l_dis && l_complete && !kill)
			l_bad <= 1'b1;                               // data after the last row
		if (l_end) begin
			l_done <= 1'b1;
			l_ok   <= lkind == K_EOF && l_complete && !l_half && !l_bad;
			if (lkind == K_EOF && !kill && (!l_complete || l_half || l_bad))
				err_frame <= 1'b1;
		end
		if (fst != F_IDLE && !l_done && l_hdr && !l_busy) begin  // a header inside a frame
			l_done    <= 1'b1;
			l_ok      <= 1'b0;
			err_frame <= 1'b1;
		end

		// ---- chroma entries written
		if (c_took) begin
			c_sel <= ~c_sel;
			if (c_sel) begin
				if (!c_eol) begin
					c_mbx <= c_mbx - 8'd1;
					c_eol <= c_mbx == 8'd1;
				end else begin
					c_mbx <= h_mbw1;
					c_eol <= h_mbw1 == 8'd0;
					if (c_lr) begin
						c_complete <= 1'b1;
						if (c_mby != 8'd0 || c_sub != 3'd7 - vp2)
							c_bad <= 1'b1;
					end else if (c_sub == 3'd7) begin
						c_sub <= 3'd0;
						c_mby <= c_mby - 8'd1;
						if (c_mby == 8'd0)
							c_bad <= 1'b1;
					end else
						c_sub <= c_sub + 3'd1;
				end
			end
		end
		if (c_dis && c_complete && !kill)
			c_bad <= 1'b1;
		if (c_end) begin
			c_done <= 1'b1;
			c_ok   <= ckind == K_EOF && c_complete && !c_sel && !c_bad;
			if (ckind == K_EOF && !kill && (!c_complete || c_sel || c_bad))
				err_frame <= 1'b1;
		end
		if (fst != F_IDLE && !c_done && c_hdr && !c_busy) begin
			c_done    <= 1'b1;
			c_ok      <= 1'b0;
			err_frame <= 1'b1;
		end
		if (fst == F_DROP) begin
			if (l_drop_pop && l_term) l_done <= 1'b1;
			if (c_drop_pop && c_term) c_done <= 1'b1;
			if (l_done && c_done) fst <= F_IDLE;
		end

		if (both_hdr && !tag_eq) begin                   // the FIFOs are out of step
			err_frame <= 1'b1;
			pend_disc <= 1'b1;
		end

		// ---- frame open
		if (open) begin
			l_done <= 1'b0; c_done <= 1'b0; l_ok <= 1'b0; c_ok <= 1'b0;
			if (en && any_free) begin
				fst <= F_WRITE;
				kill <= 1'b0;
				cur <= first_free;
				b_free[first_free] <= 1'b0;
				q_mem[q_w[1:0]] <= {first_free, c_dout[55:54], c_dout[53] | pend_disc, c_dout[48:0]};
				h_mbw1 <= hd_mbw1;
				h_vpad <= c_dout[52:49];
				t_nz   <= c_dout[52:49] != 4'd0;
				t_nv   <= 4'd0 - c_dout[52:49];
				t_23v  <= 5'd23 - {1'b0, c_dout[52:49]};
				t_8w   <= 4'd8 - {1'b0, c_dout[52:50]};
				t_40w  <= 6'd40 - {3'd0, c_dout[52:50]};
				lwrap  <= 17'd400 - hd_rowbytes;
				cwrap  <= 17'd328 - hd_rowbytes;
				hi0 <= in_base[31:22] + {8'd0, first_free};
				hi1 <= in_base[31:22] + {8'd0, first_free} + 10'd1;
				la  <= {1'b0, in_base[21:12], 12'd0};
				ca  <= {1'b0, in_base[21:12], 12'd0} + 23'd256;
				l_rep <= 4'd0; c_rep <= 3'd0;
				l_mbx <= hd_mbw1; l_mby <= hd_mbh1; l_sub <= 4'd0; l_eol <= hd_mbw1 == 8'd0;
				c_mbx <= hd_mbw1; c_mby <= hd_mbh1; c_sub <= 3'd0; c_eol <= hd_mbw1 == 8'd0;
				l_half <= 1'b0; l_complete <= 1'b0; l_bad <= 1'b0;
				c_sel <= 1'b0; c_complete <= 1'b0; c_bad <= 1'b0;
			end else begin
				fst <= F_DROP;
				if (en) begin
					drop_pulse <= 1'b1;
					if (BUG != 14) pend_disc <= 1'b1;
				end
			end
		end

		// ---- video reset: nothing more will come for the frame in progress
		if (vflush && fst != F_IDLE) begin
			l_done <= 1'b1; c_done <= 1'b1; l_ok <= 1'b0; c_ok <= 1'b0;
			if (fst == F_WRITE && !frame_end) kill <= 1'b1;
		end

		// ---- frame end
		if (frame_end) begin
			fst  <= F_IDLE;
			kill <= 1'b0;
			if (good) begin
				q_w       <= q_w + 3'd1;
				pend_disc <= 1'b0;
			end else begin
				if (BUG != 13) b_free[cur] <= 1'b1;
				pend_disc   <= 1'b1;
			end
		end

		// ---- hand-off and release
		if (frm_valid && frm_ready) begin
			q_r            <= q_r + 3'd1;
			b_enc[frm_buf] <= 1'b1;
		end
		if (rel_valid && rel_buf != 2'd3 && b_enc[rel_buf]) begin
			b_enc[rel_buf]  <= 1'b0;
			b_free[rel_buf] <= 1'b1;
		end

		// ---- disabled
		if (!en) begin
			if (fst == F_WRITE && !frame_end) kill <= 1'b1;
			q_r       <= q_w;
			b_free    <= 3'b111;
			b_enc     <= 3'b000;
			pend_disc <= 1'b1;
			err_axi   <= 1'b0;
			err_frame <= 1'b0;
		end
	end
endmodule
`default_nettype wire
