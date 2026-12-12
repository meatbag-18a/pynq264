// Phase 5 end to end (capture top's audio path without the PS7): hdmi_tx_core (tone) ->
// serialisers -> skewed, jittery lanes -> RX PHY models -> hdmi_rx_core + repeater ->
// hdmi_audio #(.CAPTURE_OUT(1)) (decoder -> audio FIFO, read side on aclk) -> cap_audio
// (GP0 register slave and S_AXI_HP0 write master as ports for the cocotb models).
// Derived from sim/hdmi/tb/audio_tb.v.
// With the bring-up status words (hdmi_gp0_status -> cap_audio EXT_ST), wired as in
// hdmi_rx_board #(.STATUS_GP0(1)); the flags the bench has no source for are constants.
module capture_tb (
	input  wire         clk_x1,
	input  wire         clk_x5,
	input  wire         clk_sys,
	input  wire         aclk,
	input  wire         aresetn,
	input  wire         rst,
	input  wire         rx_rst,
	input  wire [31:0]  rx_khz,
	output wire         s_valid,
	// GP0 slave
	input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
	input  wire        awvalid, output wire       awready,
	input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
	input  wire        wvalid,  output wire       wready,
	output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
	input  wire        bready,
	input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
	input  wire        arvalid, output wire       arready,
	output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
	output wire        rlast,  output wire        rvalid, input  wire       rready,
	// HP0 master
	output wire [31:0] hp_awaddr, output wire [3:0] hp_awlen, output wire [3:0] hp_awcache,
	output wire [2:0]  hp_awprot, output wire hp_awvalid, input wire hp_awready,
	output wire [63:0] hp_wdata, output wire [7:0] hp_wstrb, output wire hp_wlast, output wire hp_wvalid,
	input  wire        hp_wready, input wire [1:0] hp_bresp, input wire hp_bvalid, output wire hp_bready,
	output wire        irq
);
	wire rrst = rst | rx_rst;
	wire [9:0] q0, q1, q2;
	hdmi_tx_core #(.SIM_SMALL(1)) src (.clk(clk_x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	wire [2:0] ser, line;
	xil_oserdes10 o0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q0), .q(ser[0]));
	xil_oserdes10 o1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q1), .q(ser[1]));
	xil_oserdes10 o2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q2), .q(ser[2]));
	serial_line #(.SKEW(700),  .FUZZ(200), .SEED(51)) sl0 (.i(ser[0]), .o(line[0]));
	serial_line #(.SKEW(2400), .FUZZ(200), .SEED(52)) sl1 (.i(ser[1]), .o(line[1]));
	serial_line #(.SKEW(100),  .FUZZ(200), .SEED(53)) sl2 (.i(ser[2]), .o(line[2]));

	wire [2:0]  ld;
	wire [14:0] tap;
	wire [9:0]  raw [0:2];
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		wire d, db;
		IBUFDS_DIFF_OUT ib (.I(line[i]), .IB(~line[i]), .O(d), .OB(db));
		xil_iserdes10 is (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rrst), .din(d), .din_b(db),
			.dly_ld(ld[i]), .dly_tap(tap[5*i +: 5]), .q(raw[i]));
	end endgenerate

	wire [9:0]  s0, s1, s2;
	wire        tap_isl, tap_isl_start;
	wire [11:0] tap_nib;
	wire        tap_hdmi, err_any, h_pol, v_pol, interlaced;
	wire [2:0]  lane_locked;
	wire [12:0] h_total, h_active;
	wire [11:0] v_total, v_active;
	hdmi_rx_core #(.WIN_LOG2(8), .MIN_TOK(16)) core (.clk(clk_x1), .rst(rrst), .rescan(1'b0), .clr(1'b0),
		.raw0(raw[0]), .raw1(raw[1]), .raw2(raw[2]), .dly_ld(ld), .dly_tap(tap),
		.s0(s0), .s1(s1), .s2(s2), .s_valid(s_valid),
		.tap_de(), .tap_hsync(), .tap_vsync(), .tap_rgb(), .tap_isl(tap_isl), .tap_isl_start(tap_isl_start),
		.tap_isl_nib(tap_nib), .tap_hdmi(tap_hdmi), .lane_locked(lane_locked), .eye_len(), .eye_start(),
		.offsets(), .scans(), .delays(), .relocks(), .err_invalid(), .err_disp(), .err_any(err_any),
		.h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active), .h_pol(h_pol),
		.v_pol(v_pol), .interlaced(interlaced), .frames());
	wire [127:0] st;
	wire         st_clr;
	hdmi_gp0_status gs (.clk_px(clk_x1), .rst_px(rrst), .clr_px(1'b0), .clr_tog(st_clr),
		.err_any(err_any), .err_last(1'b0), .flags({interlaced, 2'b00, tap_hdmi, s_valid, 3'b111}),
		.lane_locked(lane_locked), .v_pol(v_pol), .h_pol(h_pol), .rx_cls(2'd2), .drp_error(1'b0),
		.core_locked(1'b1), .h_active(h_active), .h_total(h_total), .v_active(v_active),
		.v_total(v_total), .rx_khz(rx_khz[17:0]), .st(st));
	wire [9:0] t0, t1, t2;
	hdmi_repeater rep (.clk(clk_x1), .valid(s_valid), .s0(s0), .s1(s1), .s2(s2), .q0(t0), .q1(t1), .q2(t2));

	wire        c_valid, c_ready;
	wire [63:0] c_data;
	wire [32:0] c_pts_gray, pts_now;
	hdmi_audio #(.CAP_AW(8), .HOLD_LOG2(8), .CAPTURE_OUT(1)) a (.clk_px(clk_x1), .rst_px(rrst), .clr_px(1'b0),
		.tap_isl(tap_isl), .tap_isl_start(tap_isl_start), .tap_isl_nib(tap_nib),
		.clk_sys(clk_sys), .rx_khz(rx_khz),
		.tck(1'b0), .jsel(1'b0), .jcapture(1'b0), .jshift(1'b0), .jupdate(1'b0), .jtdi(1'b0), .jtdo(),
		.aud_seen(), .clk_rd(aclk), .m_valid_o(c_valid), .m_data_o(c_data), .m_ready_i(c_ready), .pts_gray_o(c_pts_gray));
	pts_sync ptsy (.clk(aclk), .gray(c_pts_gray), .pts(pts_now));
	cap_audio #(.EXT_ST(1)) cap (.aclk(aclk), .aresetn(aresetn),
		.awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
		.wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
		.bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
		.arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
		.rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
		.s_valid(c_valid), .s_data(c_data), .s_ready(c_ready),
		.hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache), .hp_awprot(hp_awprot),
		.hp_awvalid(hp_awvalid), .hp_awready(hp_awready), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb),
		.hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_bresp(hp_bresp),
		.hp_bvalid(hp_bvalid), .hp_bready(hp_bready), .irq(irq), .pts_now(pts_now),
		.ext_st(st), .ext_clr(st_clr));
endmodule
