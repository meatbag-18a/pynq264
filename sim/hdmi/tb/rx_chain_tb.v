// TX core -> serialisers -> skewed, jittery lanes -> RX PHY (IDELAY +
// ISERDES models) -> lane aligners -> deskew -> decoder.
module rx_chain_tb #(
	parameter integer SKEW0 = 300, SKEW1 = 1500, SKEW2 = 4200, FUZZ = 200,
	parameter integer BUG = 0        // rx_deskew broken variant
) (
	input  wire        clk_x1,
	input  wire        clk_x5,
	input  wire        rst,
	input  wire        rescan,
	output wire [9:0]  q0, q1, q2,            // transmitted symbols
	output wire [9:0]  s0, s1, s2,            // deskewed received symbols
	output wire [2:0]  lane_locked,
	output wire        deskew_locked,
	output wire [14:0] eye_len,               // {l2, l1, l0}
	output wire [11:0] offsets,
	output wire [8:0]  delays,
	output wire        de, hsync, vsync, isl, isl_start,
	output wire [23:0] rgb,
	output wire [11:0] isl_nib,
	output wire [2:0]  err_invalid, err_disp,
	output wire [12:0] h_total, h_active,
	output wire [11:0] v_total, v_active
);
	hdmi_tx_core #(.SIM_SMALL(1)) tx (.clk(clk_x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	wire [2:0] ser, line;
	xil_oserdes10 o0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q0), .q(ser[0]));
	xil_oserdes10 o1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q1), .q(ser[1]));
	xil_oserdes10 o2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q2), .q(ser[2]));
	serial_line #(.SKEW(SKEW0), .FUZZ(FUZZ), .SEED(11)) sl0 (.i(ser[0]), .o(line[0]));
	serial_line #(.SKEW(SKEW1), .FUZZ(FUZZ), .SEED(22)) sl1 (.i(ser[1]), .o(line[1]));
	serial_line #(.SKEW(SKEW2), .FUZZ(FUZZ), .SEED(33)) sl2 (.i(ser[2]), .o(line[2]));

	wire [9:0] raw [0:2];
	wire [9:0] w [0:2];
	wire [2:0] wctrl, ld;
	wire [4:0] tap [0:2];
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		wire d, db;
		IBUFDS_DIFF_OUT ib (.I(line[i]), .IB(~line[i]), .O(d), .OB(db));
		xil_iserdes10 is (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .din(d), .din_b(db),
			.dly_ld(ld[i]), .dly_tap(tap[i]), .q(raw[i]));
		rx_lane_align #(.WIN_LOG2(8), .SETTLE(32), .MIN_TOK(16)) al (.clk(clk_x1), .rst(rst), .rescan(rescan),
			.raw(raw[i]), .dly_ld(ld[i]), .dly_tap(tap[i]), .word(w[i]), .word_ctrl(wctrl[i]), .word_invalid(),
			.locked(lane_locked[i]), .eye_start(), .eye_len(eye_len[5*i +: 5]), .offset(offsets[4*i +: 4]), .scans());
	end endgenerate
	wire [2:0] sc;
	rx_deskew #(.BUG(BUG)) dsk (.clk(clk_x1), .rst(rst | ~&lane_locked), .w0(w[0]), .w1(w[1]), .w2(w[2]), .ctrl(wctrl),
		.s0(s0), .s1(s1), .s2(s2), .s_ctrl(sc), .locked(deskew_locked), .delays(delays), .relocks());
	rx_decode dec (.clk(clk_x1), .en(deskew_locked), .s0(s0), .s1(s1), .s2(s2), .de(de), .hsync(hsync),
		.vsync(vsync), .rgb(rgb), .isl(isl), .isl_nib(isl_nib), .isl_start(isl_start), .hdmi_mode(),
		.err_invalid(err_invalid), .err_disp(err_disp));
	rx_mode_detect md (.clk(clk_x1), .de(de), .hsync(hsync), .vsync(vsync), .h_total(h_total), .h_active(h_active),
		.v_total(v_total), .v_active(v_active), .h_pol(), .v_pol(), .interlaced(), .frames());
endmodule
