// Phase 4 D2 end to end: hdmi_tx_core (tone, InfoFrames, ACR) -> serialisers
// -> skewed, jittery lanes -> RX PHY models -> hdmi_rx_core -> repeater,
// with hdmi_audio on the capture tap (decoder -> FIFO -> capture RAM ->
// JTAG data register). The test drives the raw BSCANE2 signals like the TAP.
// rx_rst / rx_khz: the RX reset and measured TMDS clock as hdmi_rx_board
// drives them (reset_sync on MMCM lock, rx_clock_ctrl.tmds_khz), for the
// mode-change test; the source keeps running across them.
module audio_tb #(
	parameter integer CAP_AW = 8
) (
	input  wire         clk_x1,
	input  wire         clk_x5,
	input  wire         clk_sys,
	input  wire         rst,
	input  wire         rx_rst,
	input  wire [31:0]  rx_khz,
	input  wire         tck, jsel, jcapture, jshift, jupdate, jtdi,
	output wire         jtdo,
	output wire [9:0]   t0, t1, t2,
	output wire         s_valid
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
	hdmi_rx_core #(.WIN_LOG2(8), .MIN_TOK(16)) core (.clk(clk_x1), .rst(rrst), .rescan(1'b0), .clr(1'b0),
		.raw0(raw[0]), .raw1(raw[1]), .raw2(raw[2]), .dly_ld(ld), .dly_tap(tap),
		.s0(s0), .s1(s1), .s2(s2), .s_valid(s_valid),
		.tap_de(), .tap_hsync(), .tap_vsync(), .tap_rgb(), .tap_isl(tap_isl), .tap_isl_start(tap_isl_start),
		.tap_isl_nib(tap_nib), .tap_hdmi(), .lane_locked(), .eye_len(), .eye_start(), .offsets(), .scans(),
		.delays(), .relocks(), .err_invalid(), .err_disp(),
		.h_total(), .h_active(), .v_total(), .v_active(), .h_pol(), .v_pol(), .interlaced(), .frames());
	hdmi_repeater rep (.clk(clk_x1), .valid(s_valid), .s0(s0), .s1(s1), .s2(s2), .q0(t0), .q1(t1), .q2(t2));

	hdmi_audio #(.CAP_AW(CAP_AW), .HOLD_LOG2(8)) a (.clk_px(clk_x1), .rst_px(rrst), .clr_px(1'b0),
		.tap_isl(tap_isl), .tap_isl_start(tap_isl_start), .tap_isl_nib(tap_nib),
		.clk_sys(clk_sys), .rx_khz(rx_khz),
		.tck(tck), .jsel(jsel), .jcapture(jcapture), .jshift(jshift), .jupdate(jupdate), .jtdi(jtdi), .jtdo(jtdo),
		.aud_seen());
endmodule
