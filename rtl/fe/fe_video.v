// Mode A (H.264) capture front end, video half (docs/frontend-interface.md): listens on the
// capture tap of hdmi_rx_board and writes the frames to encode, as YCbCr 4:2:0 8-bit
// BT.709, MB-tiled (384 B per MB, docs/h264-core.md D8 / 4.1) and padded to macroblock
// multiples, into one of three input buffers in DDR; complete frames are handed to the
// encoder half.
//
//   pixel clock: fe_frame (frame selection, markers) -> fe_csc (4:2:2 unpack, colour
//                matrix) -> fe_ds (column padding, 4:2:0) -> fe_pack (64-bit beats)
//   crossing:    two fe_afifo (luma, chroma; 512 x 67 block RAM each)
//   FCLK0:       fe_inwr (tiled addresses, row padding, AXI3 write master, 3 buffers,
//                hand-off)
//
// The passthrough does not depend on this block: its only inputs from the HDMI side are
// the tap, the mode detector's values, the AVI fields and the PTS.
//
// Clock crossings: the FIFOs; fe_cfg[3:0] (quasi-static) by two flops into the pixel
// clock; the PTS by Gray code (pts_sync); `unsup` (a level) and the overflow event (a
// toggle) by two flops into FCLK0; the video reset, stretched to 32 pixel clocks, by two
// flops into FCLK0 (it flushes the FIFOs' read sides and ends the frame in progress).
//
// fe_cfg: [0] output range full (1) or limited (0); [1] encode every frame (0: every
// second frame of sources faster than 37.5 fps); [3:2] input range override (0 / 3 auto
// from the AVI InfoFrame, 1 full, 2 limited; fe_frame). fe_err (sticky until fe_enable falls):
// [0] AXI write error, [1] FIFO overflow (a frame was lost in the pixel domain), [2]
// unsupported mode or input format, [3] internal framing error (should never be set).
`default_nettype none
module fe_video #(
	parameter [31:0]  IN_STRIDE   = 32'h0040_0000,
	parameter integer FIFO_AW     = 9,
	parameter integer HALVE_BELOW = 2400,      // 90 kHz ticks per frame
	parameter integer MAXO        = 8,         // AXI bursts outstanding
	parameter integer BUG         = 0          // bench self-test (sim/fe/run.py --bugs)
) (
	// from hdmi_rx_board (pixel clock, except pts_gray)
	input  wire        vid_clk,
	input  wire        vid_rst,
	input  wire [27:0] vid_tap,      // {de, hsync, vsync, hdmi, rgb[23:0]}
	input  wire [52:0] vid_mode,     // {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total}
	input  wire [20:0] vid_avi,      // {avi_valid, vic[7:0], yq[1:0], q[1:0], ec[2:0], c[1:0], y[2:0]}
	input  wire [32:0] pts_gray,     // 90 kHz PTS, Gray code (any clock)
	// encoder half (FCLK0)
	input  wire        ps_clk,
	input  wire        fe_enable,
	input  wire [31:0] fe_cfg,
	input  wire [31:0] in_base,
	input  wire [3:0]  axi_cache,
	input  wire [2:0]  axi_prot,
	input  wire        rel_valid,
	input  wire [1:0]  rel_buf,
	output wire        frm_valid,
	input  wire        frm_ready,
	output wire [1:0]  frm_buf,
	output wire [32:0] frm_pts,
	output wire [7:0]  frm_mbw,
	output wire [7:0]  frm_mbh,
	output wire [7:0]  frm_flags,
	output wire        drop_pulse,
	output wire [3:0]  fe_err,
	// AXI3 write master (S_AXI_HP, 64-bit, FCLK0; AWSIZE = 3, AWBURST = INCR, one ID)
	output wire [31:0] hp_awaddr,
	output wire [3:0]  hp_awlen,
	output wire [3:0]  hp_awcache,
	output wire [2:0]  hp_awprot,
	output wire        hp_awvalid,
	input  wire        hp_awready,
	output wire [63:0] hp_wdata,
	output wire [7:0]  hp_wstrb,
	output wire        hp_wlast,
	output wire        hp_wvalid,
	input  wire        hp_wready,
	input  wire [1:0]  hp_bresp,
	input  wire        hp_bvalid,
	output wire        hp_bready
);
	// ---------------- video reset, stretched (asynchronous assertion: the clock may be
	// stopped), for the pixel-domain logic and, synchronised, for the FCLK0 side
	reg       vrst = 1'b1;
	reg [4:0] vrst_cnt = 5'd0;
	always @(posedge vid_clk or posedge vid_rst)
		if (vid_rst) begin
			vrst     <= 1'b1;
			vrst_cnt <= 5'd0;
		end else begin
			if (vrst_cnt != 5'd31)
				vrst_cnt <= vrst_cnt + 5'd1;
			else
				vrst <= 1'b0;
		end
	// a second copy of vrst for the two FIFO write sides (high fanout, far from the
	// other loads). Same sequence as vrst (both set together, both low once vrst_cnt has
	// saturated at 31), but a different D function, so Yosys does not merge the two.
	reg       vrst_f = 1'b1;
	always @(posedge vid_clk or posedge vid_rst)
		if (vid_rst)
			vrst_f <= 1'b1;
		else
			vrst_f <= vrst_cnt != 5'd31;
	// a third copy for fe_pack (its sof / kill / ovf terms and registers were the
	// largest group of cp19's worst clk_px paths from vrst). The same sequence again
	// (vrst is high whenever vrst_cnt != 31), with yet another D function.
	reg       vrst_p = 1'b1;
	always @(posedge vid_clk or posedge vid_rst)
		if (vid_rst)
			vrst_p <= 1'b1;
		else
			vrst_p <= vrst && vrst_cnt != 5'd31;

	wire [3:0]  cfg_v;
	sync_bits #(4) scfg (.clk(vid_clk), .d(fe_cfg[3:0]), .q(cfg_v));
	wire [32:0] pts_v;
	pts_sync spts (.clk(vid_clk), .gray(pts_gray), .pts(pts_v));

	// ---------------- pixel domain
	wire        s_v, s_sof, s_eol, s_lastrow, s_abort, is422, unsup, ovf;
	wire [23:0] s_d;
	wire [3:0]  sel, sel_req;
	wire        csc_ready, csc_hold;
	wire [32:0] hdr_pts;
	wire [7:0]  hdr_mbw, hdr_mbh;
	wire [3:0]  hdr_vpad;
	wire        hdr_disc, hdr_ycc, hdr_lim;
	fe_frame #(.HALVE_BELOW(HALVE_BELOW), .BUG(BUG)) frame (.clk(vid_clk), .rst(vrst), .tap(vid_tap), .mode(vid_mode),
		.avi(vid_avi), .pts(pts_v), .cfg_full(cfg_v[0]), .cfg_every(cfg_v[1]), .cfg_range(cfg_v[3:2]), .disc_set(ovf),
		.s_v(s_v), .s_d(s_d), .s_sof(s_sof), .s_eol(s_eol), .s_lastrow(s_lastrow), .s_abort(s_abort),
		.sel_req(sel_req), .csc_sel(sel), .csc_ready(csc_ready), .hold(csc_hold), .is422(is422), .hdr_pts(hdr_pts), .hdr_mbw(hdr_mbw), .hdr_mbh(hdr_mbh),
		.hdr_vpad(hdr_vpad), .hdr_disc(hdr_disc), .hdr_ycc(hdr_ycc), .hdr_lim(hdr_lim), .unsup(unsup));

	wire        k_v, k_sof, k_eol, k_lastrow, k_abort;
	wire [7:0]  k_y, k_cb, k_cr;
	fe_csc #(.BUG(BUG)) csc (.clk(vid_clk), .sel_req(sel_req), .hold(csc_hold), .sel(sel), .ready(csc_ready),
		.is422(is422), .i_v(s_v), .i_d(s_d), .i_sof(s_sof), .i_eol(s_eol),
		.i_lastrow(s_lastrow), .i_abort(s_abort), .o_v(k_v), .o_y(k_y), .o_cb(k_cb), .o_cr(k_cr),
		.o_sof(k_sof), .o_eol(k_eol), .o_lastrow(k_lastrow), .o_abort(k_abort));

	wire        y_v, y_sof, y_eol, y_lastrow, c_v, c_eol, c_lastrow, d_abort;
	wire [7:0]  y, c_cb, c_cr;
	fe_ds #(.BUG(BUG)) ds (.clk(vid_clk), .rst(vrst), .i_v(k_v), .i_y(k_y), .i_cb(k_cb), .i_cr(k_cr), .i_sof(k_sof),
		.i_eol(k_eol), .i_lastrow(k_lastrow), .i_abort(k_abort), .y_v(y_v), .y(y), .y_sof(y_sof),
		.y_eol(y_eol), .y_lastrow(y_lastrow), .c_v(c_v), .c_cb(c_cb), .c_cr(c_cr), .c_eol(c_eol),
		.c_lastrow(c_lastrow), .o_abort(d_abort));

	wire        l_push, c_push, l_full, c_full;
	wire [66:0] l_din, c_din;
	wire [63:0] hdr = {8'd0, hdr_lim, hdr_ycc, hdr_disc, hdr_vpad, hdr_mbh, hdr_mbw, hdr_pts};
	fe_pack #(.BUG(BUG)) pack (.clk(vid_clk), .rst(vrst_p), .hdr(hdr), .y_v(y_v), .y(y), .y_sof(y_sof), .y_eol(y_eol),
		.y_lastrow(y_lastrow), .c_v(c_v), .c_cb(c_cb), .c_cr(c_cr), .c_eol(c_eol), .c_lastrow(c_lastrow),
		.i_abort(d_abort), .l_push(l_push), .l_din(l_din), .l_full(l_full), .c_push(c_push),
		.c_din(c_din), .c_full(c_full), .ovf(ovf));
	reg ovf_tog = 1'b0;
	always @(posedge vid_clk)
		if (ovf) ovf_tog <= ~ovf_tog;

	// ---------------- crossing
	wire        l_valid, c_valid, l_pop, c_pop, l_more, vflush;
	wire [66:0] l_dout, c_dout;
	fe_afifo #(.W(67), .AW(FIFO_AW), .BUG(BUG)) lfifo (.wclk(vid_clk), .wrst(vrst_f), .push(l_push), .din(l_din),
		.full(l_full), .rclk(ps_clk), .pop(l_pop), .dout(l_dout), .valid(l_valid), .more(l_more), .rflush(vflush));
	fe_afifo #(.W(67), .AW(FIFO_AW), .BUG(BUG)) cfifo (.wclk(vid_clk), .wrst(vrst_f), .push(c_push), .din(c_din),
		.full(c_full), .rclk(ps_clk), .pop(c_pop), .dout(c_dout), .valid(c_valid), .more(), .rflush());
	wire unsup_p, ovf_p;
	sync_bits #(2) sst (.clk(ps_clk), .d({unsup, ovf_tog}), .q({unsup_p, ovf_p}));

	// ---------------- FCLK0
	wire err_axi, err_frame;
	fe_inwr #(.STRIDE(IN_STRIDE), .MAXO(MAXO), .BUG(BUG)) inwr (.clk(ps_clk), .en(fe_enable), .vflush(vflush),
		.in_base(in_base),
		.l_valid(l_valid), .l_more(l_more), .l_dout(l_dout), .l_pop(l_pop), .c_valid(c_valid), .c_dout(c_dout), .c_pop(c_pop),
		.hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awvalid(hp_awvalid), .hp_awready(hp_awready),
		.hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb), .hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid),
		.hp_wready(hp_wready), .hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid), .hp_bready(hp_bready),
		.rel_valid(rel_valid), .rel_buf(rel_buf), .frm_valid(frm_valid), .frm_ready(frm_ready),
		.frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw), .frm_mbh(frm_mbh), .frm_flags(frm_flags),
		.drop_pulse(drop_pulse), .err_axi(err_axi), .err_frame(err_frame));
	assign hp_awcache = axi_cache;
	assign hp_awprot  = axi_prot;

	reg ovf_d = 1'b0, err_ovf = 1'b0, err_unsup = 1'b0;
	always @(posedge ps_clk) begin
		ovf_d <= ovf_p;
		if (!fe_enable) begin
			err_ovf   <= 1'b0;
			err_unsup <= 1'b0;
		end else begin
			if (ovf_p != ovf_d) err_ovf <= 1'b1;
			if (unsup_p) err_unsup <= 1'b1;
		end
	end
	assign fe_err = {err_frame, err_unsup, err_ovf, err_axi};
endmodule
`default_nettype wire
