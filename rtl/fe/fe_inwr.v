// Mode A video front end, input-frame writer (FCLK0): reads the luma and chroma FIFOs
// (entry format: fe_pack.v), writes each frame MB-tiled into one of NBUF = 3 input buffers
// in DDR through an AXI3 64-bit write master, and hands complete frames to the encoder
// half (docs/frontend-interface.md).
//
// Layout (docs/h264-core.md D8 / 4.1): MB n of the frame at buffer + 384 n; in it luma row
// r at 16 r (16 B), Cb row r at 256 + 8 r, Cr row r at 320 + 8 r (8 B each). So a luma
// line becomes one 2-beat burst per MB and a chroma row one 1-beat burst per MB and
// component, 384 B apart. Bursts are 16-byte aligned and never cross 4 KiB. Entries of the
// last picture row (flag [64]) are written again, 16 B (luma) or 8 B (chroma) further on,
// for each of the vpad (vpad / 2) padding rows; those bursts queue up in the FIFOs and
// drain in the vertical blanking.
//
// AXI: one ID, up to MAXO bursts outstanding; AW and W of a burst are issued together (W
// starts in the same clock as AWVALID); a new burst can follow in the clock in which the
// previous one's AW and last W beat are accepted. Luma and chroma bursts alternate when
// both wait.
//
// Frames: with both FIFO heads on a header the frame is opened: with a free buffer (and
// `en`) it is written, otherwise dropped (drop_pulse if enabled) by discarding entries up
// to the terminators. A written frame is handed over (frm_*) after both end-of-frame
// entries and all B responses, if nothing went wrong; otherwise its buffer is freed and
// the next handed-over frame carries frm_flags[0]. `vflush` (video reset) ends the frame
// in progress the same way. en = 0: the frame in progress is cut, the hand-off queue is
// emptied, all three buffers are free and the error flags are cleared.
`default_nettype none
module fe_inwr #(
	parameter [31:0]  STRIDE = 32'h0040_0000,
	parameter integer MAXO   = 8,
	parameter integer BUG    = 0
) (
	input  wire        clk,
	input  wire        en,
	input  wire        vflush,       // the FIFOs are being flushed (video reset)
	input  wire [31:0] in_base,
	// FIFO read sides
	input  wire        l_valid,
	input  wire [66:0] l_dout,
	output reg         l_pop,
	input  wire        c_valid,
	input  wire [66:0] c_dout,
	output reg         c_pop,
	// AXI3 write master
	output reg  [31:0] hp_awaddr,
	output reg  [3:0]  hp_awlen,
	output reg         hp_awvalid = 1'b0,
	input  wire        hp_awready,
	output wire [63:0] hp_wdata,
	output wire [7:0]  hp_wstrb,
	output wire        hp_wlast,
	output reg         hp_wvalid = 1'b0,
	input  wire        hp_wready,
	input  wire [1:0]  hp_bresp,
	input  wire        hp_bvalid,
	output wire        hp_bready,
	// hand-off
	input  wire        rel_valid,
	input  wire [1:0]  rel_buf,
	output reg         frm_valid = 1'b0,
	input  wire        frm_ready,
	output reg  [1:0]  frm_buf,
	output reg  [32:0] frm_pts,
	output reg  [7:0]  frm_mbw, frm_mbh,
	output reg  [7:0]  frm_flags,
	output reg         drop_pulse = 1'b0,
	output reg         err_axi = 1'b0,
	output reg         err_frame = 1'b0
);
	localparam [1:0] K_DATA = 2'd0, K_HDR = 2'd1, K_EOF = 2'd2, K_ABORT = 2'd3;
	localparam [1:0] F_IDLE = 2'd0, F_WRITE = 2'd1, F_DROP = 2'd2;

	wire [1:0]  lkind = l_dout[66:65];
	wire [1:0]  ckind = c_dout[66:65];
	wire        l_lr = l_dout[64], c_lr = c_dout[64];

	reg  [1:0]  fst = F_IDLE;
	reg         kill = 1'b0;             // the frame being written will not be handed over
	reg         l_done = 1'b0, c_done = 1'b0, l_ok = 1'b0, c_ok = 1'b0;
	reg  [2:0]  b_free = 3'b111;         // buffer is free
	reg  [2:0]  b_enc = 3'b000;          // buffer belongs to the encoder half
	reg  [1:0]  cur = 2'd0;
	reg         pend_disc = 1'b1;
	// header of the frame being written
	reg  [32:0] h_pts;
	reg  [7:0]  h_mbw, h_mbh;
	reg  [3:0]  h_vpad;
	reg  [2:0]  h_fl;                    // {lim, ycc, disc}
	reg  [21:0] rowbytes;                // 384 * mbw

	// ---------------- luma channel
	reg         l_half = 1'b0, l_complete = 1'b0, l_bad = 1'b0;
	reg  [63:0] l_h0;
	reg         lh_v = 1'b0;             // a 2-beat burst waits
	reg  [127:0] lh_d;
	reg  [31:0] lh_addr;
	reg  [3:0]  lh_rep;
	reg  [31:0] l_addr, l_mbrow;
	reg  [7:0]  l_mbx, l_mby;
	reg  [3:0]  l_sub;
	// ---------------- chroma channel
	reg         c_sel = 1'b0, c_complete = 1'b0, c_bad = 1'b0;
	reg         ch_v = 1'b0;             // a 1-beat burst waits
	reg  [63:0] ch_d;
	reg  [31:0] ch_addr;
	reg  [2:0]  ch_rep;
	reg  [31:0] c_addr, c_mbrow;
	reg  [7:0]  c_mbx, c_mby;
	reg  [2:0]  c_sub;

	// ---------------- AXI issue
	reg  [3:0]  outst = 4'd0;
	reg         prio_c = 1'b0;
	reg         w_two = 1'b0;
	reg  [127:0] wd;
	wire        aw_free = !hp_awvalid || hp_awready;
	wire        w_free  = !hp_wvalid || (hp_wready && !w_two);
	wire        can     = aw_free && w_free && outst < MAXO && !kill;
	wire        pick_l  = lh_v && (!ch_v || !prio_c);
	wire        iss_l   = can && pick_l;
	wire        iss_c   = can && ch_v && !pick_l;
	assign hp_wdata  = wd[63:0];
	assign hp_wstrb  = 8'hff;
	assign hp_wlast  = !w_two;
	assign hp_bready = 1'b1;
	wire        axi_idle = outst == 4'd0 && !hp_awvalid && !hp_wvalid;

	// ---------------- pops (combinational: the FIFO heads fall through)
	wire l_hdr = l_valid && lkind == K_HDR;
	wire c_hdr = c_valid && ckind == K_HDR;
	wire open  = fst == F_IDLE && l_hdr && c_hdr;
	wire l_term = lkind == K_EOF || lkind == K_ABORT;
	wire c_term = ckind == K_EOF || ckind == K_ABORT;
	wire l_dis  = kill || l_complete;                    // discard luma data
	wire c_dis  = kill || c_complete;
	// luma data: first beat into l_h0, second (with the first) into the burst register
	wire l_take0 = fst == F_WRITE && !l_done && l_valid && lkind == K_DATA && !l_dis && !l_half;
	wire l_take1 = fst == F_WRITE && !l_done && l_valid && lkind == K_DATA && !l_dis && l_half && !lh_v;
	wire c_take  = fst == F_WRITE && !c_done && c_valid && ckind == K_DATA && !c_dis && !ch_v;
	wire l_end   = fst == F_WRITE && !l_done && l_valid && l_term && (!lh_v || kill);
	wire c_end   = fst == F_WRITE && !c_done && c_valid && c_term && (!ch_v || kill);
	always @(*) begin
		l_pop = 1'b0;
		c_pop = 1'b0;
		case (fst)
			F_IDLE: begin
				l_pop = l_valid && (lkind != K_HDR || c_hdr);
				c_pop = c_valid && (ckind != K_HDR || l_hdr);
			end
			F_WRITE: begin
				l_pop = l_take0 || l_take1 || l_end ||
				        (!l_done && l_valid && lkind == K_DATA && l_dis);
				c_pop = c_take || c_end ||
				        (!c_done && c_valid && ckind == K_DATA && c_dis);
			end
			default: begin                               // F_DROP: up to the terminators
				l_pop = !l_done && l_valid && lkind != K_HDR;
				c_pop = !c_done && c_valid && ckind != K_HDR;
			end
		endcase
	end

	// first free buffer
	wire        any_free = b_free != 3'b000;
	wire [1:0]  first_free = b_free[0] ? 2'd0 : b_free[1] ? 2'd1 : 2'd2;
	wire [31:0] buf_base = {in_base[31:12], 12'd0} + (first_free == 2'd0 ? 32'd0 :
	                        first_free == 2'd1 ? STRIDE : {STRIDE[30:0], 1'b0});
	wire [7:0]  hd_mbw = l_dout[40:33];

	// hand-off queue (at most three frames wait)
	reg  [53:0] q_mem [0:3];
	reg  [2:0]  q_w = 3'd0, q_r = 3'd0;
	wire [53:0] q_head = q_mem[q_r[1:0]];
	wire        frame_end = fst == F_WRITE && l_done && c_done && (axi_idle || BUG == 12);
	wire        good = l_ok && c_ok && !kill && en;

	always @(posedge clk) begin
		drop_pulse <= 1'b0;

		// ---- AXI
		if (hp_awvalid && hp_awready)
			hp_awvalid <= 1'b0;
		if (hp_wvalid && hp_wready) begin
			if (w_two) begin
				wd[63:0] <= wd[127:64];
				w_two    <= 1'b0;
			end else
				hp_wvalid <= 1'b0;
		end
		if (iss_l) begin
			hp_awvalid <= 1'b1;
			hp_awaddr  <= lh_addr;
			hp_awlen   <= 4'd1;
			hp_wvalid  <= 1'b1;
			wd         <= lh_d;
			w_two      <= 1'b1;
			prio_c     <= 1'b1;
			if (lh_rep != 4'd0) begin
				lh_rep  <= lh_rep - 4'd1;
				lh_addr <= lh_addr + 32'd16;
			end else
				lh_v <= 1'b0;
		end
		if (iss_c) begin
			hp_awvalid <= 1'b1;
			hp_awaddr  <= ch_addr;
			hp_awlen   <= 4'd0;
			hp_wvalid  <= 1'b1;
			wd[63:0]   <= ch_d;
			w_two      <= 1'b0;
			prio_c     <= 1'b0;
			if (ch_rep != 3'd0) begin
				ch_rep  <= ch_rep - 3'd1;
				ch_addr <= ch_addr + 32'd8;
			end else
				ch_v <= 1'b0;
		end
		outst <= outst + (iss_l || iss_c) - hp_bvalid;
		if (hp_bvalid && hp_bresp != 2'b00) begin
			err_axi <= 1'b1;
			kill    <= 1'b1;
		end
		if (kill) begin
			lh_v <= 1'b0;
			ch_v <= 1'b0;
		end

		// ---- luma data
		if (l_take0) begin
			l_h0   <= l_dout[63:0];
			l_half <= 1'b1;
		end
		if (l_take1) begin
			lh_d    <= {l_dout[63:0], l_h0};
			lh_v    <= 1'b1;
			lh_addr <= l_addr;
			lh_rep  <= (l_lr && BUG != 10) ? h_vpad : 4'd0;
			l_half  <= 1'b0;
			if (l_mbx != h_mbw - 8'd1) begin
				l_mbx  <= l_mbx + 8'd1;
				l_addr <= l_addr + 32'd384;
			end else begin
				l_mbx <= 8'd0;
				if (l_lr) begin
					l_complete <= 1'b1;
					if (l_mby != h_mbh - 8'd1 || l_sub != 4'd15 - h_vpad)
						l_bad <= 1'b1;
				end else if (l_sub == 4'd15) begin
					l_sub   <= 4'd0;
					l_mby   <= l_mby + 8'd1;
					l_mbrow <= l_mbrow + rowbytes;
					l_addr  <= l_mbrow + rowbytes;
					if (l_mby == h_mbh - 8'd1)
						l_bad <= 1'b1;
				end else begin
					l_sub  <= l_sub + 4'd1;
					l_addr <= l_mbrow + {l_sub + 4'd1, 4'd0};
				end
			end
		end
		if (fst == F_WRITE && !l_done && l_valid && lkind == K_DATA && l_complete && !kill)
			l_bad <= 1'b1;                               // data after the last row
		if (l_end) begin
			l_done <= 1'b1;
			l_ok   <= lkind == K_EOF && l_complete && !l_half && !l_bad;
			if (lkind == K_EOF && !kill && (!l_complete || l_half || l_bad))
				err_frame <= 1'b1;
		end
		if (fst != F_IDLE && !l_done && l_hdr) begin     // a header inside a frame
			l_done    <= 1'b1;
			l_ok      <= 1'b0;
			err_frame <= 1'b1;
		end

		// ---- chroma data
		if (c_take) begin
			ch_d    <= c_dout[63:0];
			ch_v    <= 1'b1;
			ch_addr <= c_addr;
			ch_rep  <= c_lr ? h_vpad[3:1] : 3'd0;
			c_sel   <= ~c_sel;
			if (!c_sel)
				c_addr <= c_addr + (BUG == 11 ? 32'd56 : 32'd64);
			else if (c_mbx != h_mbw - 8'd1) begin
				c_mbx  <= c_mbx + 8'd1;
				c_addr <= c_addr + (BUG == 11 ? 32'd328 : 32'd320);
			end else begin
				c_mbx <= 8'd0;
				if (c_lr) begin
					c_complete <= 1'b1;
					if (c_mby != h_mbh - 8'd1 || c_sub != 3'd7 - h_vpad[3:1])
						c_bad <= 1'b1;
				end else if (c_sub == 3'd7) begin
					c_sub   <= 3'd0;
					c_mby   <= c_mby + 8'd1;
					c_mbrow <= c_mbrow + rowbytes;
					c_addr  <= c_mbrow + rowbytes + 32'd256;
					if (c_mby == h_mbh - 8'd1)
						c_bad <= 1'b1;
				end else begin
					c_sub  <= c_sub + 3'd1;
					c_addr <= c_mbrow + 32'd256 + {c_sub + 3'd1, 3'd0};
				end
			end
		end
		if (fst == F_WRITE && !c_done && c_valid && ckind == K_DATA && c_complete && !kill)
			c_bad <= 1'b1;
		if (c_end) begin
			c_done <= 1'b1;
			c_ok   <= ckind == K_EOF && c_complete && !c_sel && !c_bad;
			if (ckind == K_EOF && !kill && (!c_complete || c_sel || c_bad))
				err_frame <= 1'b1;
		end
		if (fst != F_IDLE && !c_done && c_hdr) begin
			c_done    <= 1'b1;
			c_ok      <= 1'b0;
			err_frame <= 1'b1;
		end
		if (fst == F_DROP) begin
			if (l_pop && l_term) l_done <= 1'b1;
			if (c_pop && c_term) c_done <= 1'b1;
			if (l_done && c_done) fst <= F_IDLE;
		end

		// ---- frame open
		if (open) begin
			l_done <= 1'b0; c_done <= 1'b0; l_ok <= 1'b0; c_ok <= 1'b0;
			if (en && any_free) begin
				fst <= F_WRITE;
				kill <= 1'b0;
				cur <= first_free;
				b_free[first_free] <= 1'b0;
				h_pts  <= l_dout[32:0];
				h_mbw  <= hd_mbw;
				h_mbh  <= l_dout[48:41];
				h_vpad <= l_dout[52:49];
				h_fl   <= l_dout[55:53];
				rowbytes <= {hd_mbw, 8'd0} + {hd_mbw, 7'd0};
				l_addr <= buf_base; l_mbrow <= buf_base;
				c_addr <= buf_base + 32'd256; c_mbrow <= buf_base;
				l_mbx <= 8'd0; l_mby <= 8'd0; l_sub <= 4'd0;
				c_mbx <= 8'd0; c_mby <= 8'd0; c_sub <= 3'd0;
				l_half <= 1'b0; l_complete <= 1'b0; l_bad <= 1'b0;
				c_sel <= 1'b0; c_complete <= 1'b0; c_bad <= 1'b0;
				if (l_dout[55:0] != c_dout[55:0])        // the two FIFOs disagree
					err_frame <= 1'b1;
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
				q_mem[q_w[1:0]] <= {cur, h_fl[2:1], h_fl[0] | pend_disc, h_mbh, h_mbw, h_pts};
				q_w       <= q_w + 3'd1;
				pend_disc <= 1'b0;
			end else begin
				if (BUG != 13) b_free[cur] <= 1'b1;
				pend_disc   <= 1'b1;
			end
		end

		// ---- hand-off and release
		if (frm_valid && frm_ready) begin
			frm_valid      <= 1'b0;
			b_enc[frm_buf] <= 1'b1;
		end
		if (!frm_valid && q_w != q_r) begin
			frm_valid <= 1'b1;
			frm_buf   <= q_head[53:52];
			frm_flags <= {5'd0, q_head[51:49]};
			frm_mbh   <= q_head[48:41];
			frm_mbw   <= q_head[40:33];
			frm_pts   <= q_head[32:0];
			q_r       <= q_r + 3'd1;
		end
		if (rel_valid && rel_buf != 2'd3 && b_enc[rel_buf]) begin
			b_enc[rel_buf]  <= 1'b0;
			b_free[rel_buf] <= 1'b1;
		end

		// ---- disabled
		if (!en) begin
			if (fst == F_WRITE && !frame_end) kill <= 1'b1;
			q_r       <= q_w;
			frm_valid <= 1'b0;
			b_free    <= 3'b111;
			b_enc     <= 3'b000;
			pend_disc <= 1'b1;
			err_axi   <= 1'b0;
			err_frame <= 1'b0;
		end
	end
endmodule
`default_nettype wire
