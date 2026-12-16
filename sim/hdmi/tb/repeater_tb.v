// Phase 3 end to end at the serial level: source -> lanes (skew, jitter,
// optional cut) -> RX PHY models -> hdmi_rx_core -> hdmi_repeater ->
// hdmi_tx_phy (OSERDES models) -> serial outputs sampled by the test.
module repeater_tb (
	input  wire        clk_x1,
	input  wire        clk_x5,
	input  wire        rst,
	input  wire        cut,                 // 1: input lanes stuck low (source unplugged)
	// rx_rst_ctrl on the receive side (drop-out fixes F2/F3): the RX MMCM's LOCKED and the fix
	// modes; rst still resets everything (the source and the bench start)
	input  wire        locked_raw, lockf, txsplit,
	output wire [9:0]  q0, q1, q2,          // source symbols
	output wire [9:0]  t0, t1, t2,          // repeater output symbols
	output wire        out_clk, output wire [2:0] out_d,   // serial outputs (P legs)
	output wire        s_valid,
	output wire [2:0]  lane_locked,
	output wire        tap_de, tap_isl_start,
	output wire [23:0] tap_rgb,
	output wire [12:0] h_total, h_active,
	output wire [11:0] v_total, v_active,
	output wire [95:0] err_invalid, err_disp
);
	hdmi_tx_core #(.SIM_SMALL(1)) src (.clk(clk_x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	wire [2:0] ser, line;
	xil_oserdes10 o0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q0), .q(ser[0]));
	xil_oserdes10 o1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q1), .q(ser[1]));
	xil_oserdes10 o2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q2), .q(ser[2]));
	serial_line #(.SKEW(700),  .FUZZ(200), .SEED(5)) sl0 (.i(ser[0] & ~cut), .o(line[0]));
	serial_line #(.SKEW(2600), .FUZZ(200), .SEED(6)) sl1 (.i(ser[1] & ~cut), .o(line[1]));
	serial_line #(.SKEW(100),  .FUZZ(200), .SEED(7)) sl2 (.i(ser[2] & ~cut), .o(line[2]));

	reg sysclk = 1'b0;
	always #4000 sysclk = ~sysclk;
	wire rrx, rtx;
	rx_rst_ctrl rrc (.sysclk(sysclk), .rx1(clk_x1), .locked_raw(locked_raw), .cls_valid(1'b1), .idc_rdy(1'b1),
		.lockf(lockf), .txsplit(txsplit), .txresync(1'b0), .rx_rst(rrx), .tx_rst(rtx), .lk_low(), .resync());
	wire rx_rst = rst | rrx, tx_rst = rst | rtx;
	wire [2:0]  ld;
	wire [14:0] tap;
	wire [9:0]  raw [0:2];
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		wire d, db;
		IBUFDS_DIFF_OUT ib (.I(line[i]), .IB(~line[i]), .O(d), .OB(db));
		xil_iserdes10 is (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rx_rst), .din(d), .din_b(db),
			.dly_ld(ld[i]), .dly_tap(tap[5*i +: 5]), .q(raw[i]));
	end endgenerate

	wire [9:0] s0, s1, s2;
	hdmi_rx_core #(.WIN_LOG2(8), .MIN_TOK(16)) core (.clk(clk_x1), .rst(rx_rst), .rescan(1'b0), .clr(1'b0),
		.raw0(raw[0]), .raw1(raw[1]), .raw2(raw[2]), .dly_ld(ld), .dly_tap(tap),
		.s0(s0), .s1(s1), .s2(s2), .s_valid(s_valid),
		.tap_de(tap_de), .tap_hsync(), .tap_vsync(), .tap_rgb(tap_rgb), .tap_isl(), .tap_isl_start(tap_isl_start),
		.tap_isl_nib(), .tap_hdmi(), .lane_locked(lane_locked), .eye_len(), .eye_start(), .offsets(), .scans(),
		.delays(), .relocks(), .err_invalid(err_invalid), .err_disp(err_disp),
		.h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active),
		.h_pol(), .v_pol(), .interlaced(), .frames());
	hdmi_repeater rep (.clk(clk_x1), .valid(s_valid), .s0(s0), .s1(s1), .s2(s2), .q0(t0), .q1(t1), .q2(t2));
	wire clk_n;
	wire [2:0] d_n;
	hdmi_tx_phy phy (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(tx_rst), .q0(t0), .q1(t1), .q2(t2),
		.clk_p(out_clk), .clk_n(clk_n), .d_p(out_d), .d_n(d_n));
endmodule
