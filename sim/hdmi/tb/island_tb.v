// Phase 4 end to end: hdmi_tx_core (tone, AVI + Audio InfoFrames, ACR) ->
// serialisers -> skewed, jittery lanes -> RX PHY models -> hdmi_rx_core ->
// hdmi_repeater (passthrough), with hdmi_island_dec on the capture tap.
module island_tb (
	input  wire         clk_x1,
	input  wire         clk_x5,
	input  wire         rst,
	output wire [9:0]   t0, t1, t2,           // repeater output symbols
	output wire         s_valid,
	output wire [95:0]  err_invalid, err_disp,
	output wire         aud_valid,
	output wire [23:0]  aud_l, aud_r,
	output wire [10:0]  aud_flags,
	output wire [191:0] cs_l, cs_r,
	output wire         cs_valid,
	output wire [19:0]  acr_n, acr_cts, fs_hz,
	output wire [2:0]   fs_code,
	output wire         acr_valid,
	output wire [23:0]  avi_hdr, aif_hdr,
	output wire [223:0] avi_pb, aif_pb,
	output wire         avi_valid, aif_valid,
	output wire [7:0]   other_type,
	output wire [15:0]  cnt_pkt, cnt_frm, cnt_hdr_corr, cnt_hdr_bad, cnt_sub_corr, cnt_sub_bad,
	output wire [31:0]  cnt_smp,
	output wire [15:0]  cnt_perr, cnt_blk_err, cnt_aud_l1, cnt_acr, cnt_acr_bad, cnt_avi, cnt_avi_bad,
	output wire [15:0]  cnt_aif, cnt_aif_bad, cnt_null, cnt_other
);
	wire [9:0] q0, q1, q2;
	hdmi_tx_core #(.SIM_SMALL(1)) src (.clk(clk_x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	wire [2:0] ser, line;
	xil_oserdes10 o0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q0), .q(ser[0]));
	xil_oserdes10 o1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q1), .q(ser[1]));
	xil_oserdes10 o2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q2), .q(ser[2]));
	serial_line #(.SKEW(900),  .FUZZ(200), .SEED(41)) sl0 (.i(ser[0]), .o(line[0]));
	serial_line #(.SKEW(200),  .FUZZ(200), .SEED(42)) sl1 (.i(ser[1]), .o(line[1]));
	serial_line #(.SKEW(3100), .FUZZ(200), .SEED(43)) sl2 (.i(ser[2]), .o(line[2]));

	wire [2:0]  ld;
	wire [14:0] tap;
	wire [9:0]  raw [0:2];
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		wire d, db;
		IBUFDS_DIFF_OUT ib (.I(line[i]), .IB(~line[i]), .O(d), .OB(db));
		xil_iserdes10 is (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .din(d), .din_b(db),
			.dly_ld(ld[i]), .dly_tap(tap[5*i +: 5]), .q(raw[i]));
	end endgenerate

	wire [9:0]  s0, s1, s2;
	wire        tap_isl, tap_isl_start;
	wire [11:0] tap_nib;
	hdmi_rx_core #(.WIN_LOG2(8), .MIN_TOK(16)) core (.clk(clk_x1), .rst(rst), .rescan(1'b0), .clr(1'b0),
		.raw0(raw[0]), .raw1(raw[1]), .raw2(raw[2]), .dly_ld(ld), .dly_tap(tap),
		.s0(s0), .s1(s1), .s2(s2), .s_valid(s_valid),
		.tap_de(), .tap_hsync(), .tap_vsync(), .tap_rgb(), .tap_isl(tap_isl), .tap_isl_start(tap_isl_start),
		.tap_isl_nib(tap_nib), .tap_hdmi(), .lane_locked(), .eye_len(), .eye_start(), .offsets(), .scans(),
		.delays(), .relocks(), .err_invalid(err_invalid), .err_disp(err_disp),
		.h_total(), .h_active(), .v_total(), .v_active(), .h_pol(), .v_pol(), .interlaced(), .frames());
	hdmi_repeater rep (.clk(clk_x1), .valid(s_valid), .s0(s0), .s1(s1), .s2(s2), .q0(t0), .q1(t1), .q2(t2));

	hdmi_island_dec dec (.clk(clk_x1), .rst(rst), .clr(1'b0), .isl(tap_isl), .isl_start(tap_isl_start),
		.isl_nib(tap_nib), .ref_khz(20'd148500),
		.aud_valid(aud_valid), .aud_l(aud_l), .aud_r(aud_r), .aud_flags(aud_flags), .cs_l(cs_l), .cs_r(cs_r),
		.cs_valid(cs_valid), .acr_n(acr_n), .acr_cts(acr_cts), .acr_valid(acr_valid), .fs_hz(fs_hz),
		.fs_code(fs_code), .avi_hdr(avi_hdr), .avi_pb(avi_pb), .avi_valid(avi_valid), .aif_hdr(aif_hdr),
		.aif_pb(aif_pb), .aif_valid(aif_valid), .other_type(other_type), .cnt_pkt(cnt_pkt), .cnt_frm(cnt_frm),
		.cnt_hdr_corr(cnt_hdr_corr), .cnt_hdr_bad(cnt_hdr_bad), .cnt_sub_corr(cnt_sub_corr),
		.cnt_sub_bad(cnt_sub_bad), .cnt_smp(cnt_smp), .cnt_perr(cnt_perr), .cnt_blk_err(cnt_blk_err),
		.cnt_aud_l1(cnt_aud_l1), .cnt_acr(cnt_acr), .cnt_acr_bad(cnt_acr_bad), .cnt_avi(cnt_avi),
		.cnt_avi_bad(cnt_avi_bad), .cnt_aif(cnt_aif), .cnt_aif_bad(cnt_aif_bad), .cnt_null(cnt_null),
		.cnt_other(cnt_other));
endmodule
