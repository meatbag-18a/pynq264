// RX fabric core, in the recovered pixel clock domain: three lane aligners
// (driving the IDELAY taps), lane deskew, the decoder (capture tap), mode
// detection and per-lane error counters. s0..s2/s_valid are the deskewed
// symbols for the repeater; nothing on the tap side feeds back into them.
module hdmi_rx_core #(
	parameter integer WIN_LOG2 = 16,
	parameter integer MIN_TOK  = 64
) (
	input  wire        clk,
	input  wire        rst,
	input  wire        rescan,
	input  wire        clr,               // clear error counters
	input  wire [9:0]  raw0, raw1, raw2,
	output wire [2:0]  dly_ld,
	output wire [14:0] dly_tap,           // {t2, t1, t0}
	// to the repeater
	output wire [9:0]  s0, s1, s2,
	output wire        s_valid,
	// capture tap
	output wire        tap_de, tap_hsync, tap_vsync,
	output wire [23:0] tap_rgb,
	output wire        tap_isl, tap_isl_start,
	output wire [11:0] tap_isl_nib,
	output wire        tap_hdmi,
	// status
	output wire [2:0]  lane_locked,
	output wire [14:0] eye_len, eye_start,
	output wire [11:0] offsets,
	output wire [23:0] scans,
	output wire [8:0]  delays,
	output wire [7:0]  relocks,
	output reg  [95:0] err_invalid,       // 3 x 32-bit counters, lane 0 in [31:0]
	output reg  [95:0] err_disp,
	output reg         err_any = 1'b0,    // an invalid symbol on any lane (registered, per clock)
	output wire [12:0] h_total, h_active,
	output wire [11:0] v_total, v_active,
	output wire        h_pol, v_pol, interlaced,
	output wire [15:0] frames
);
	wire [9:0] raw [0:2];
	assign raw[0] = raw0; assign raw[1] = raw1; assign raw[2] = raw2;
	wire [9:0] w [0:2];
	wire [2:0] wctrl, winv;
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		rx_lane_align #(.WIN_LOG2(WIN_LOG2), .MIN_TOK(MIN_TOK)) al (.clk(clk), .rst(rst), .rescan(rescan),
			.raw(raw[i]), .dly_ld(dly_ld[i]), .dly_tap(dly_tap[5*i +: 5]), .word(w[i]),
			.word_ctrl(wctrl[i]), .word_invalid(winv[i]), .locked(lane_locked[i]),
			.eye_start(eye_start[5*i +: 5]), .eye_len(eye_len[5*i +: 5]), .offset(offsets[4*i +: 4]),
			.scans(scans[8*i +: 8]));
	end endgenerate

	// deskew reset: registered (one clock later than the lock flags; timing: lane_locked
	// -> deskew resets was a long-distance clk_px path in cap_fe_top seed 2)
	reg        dsk_rst = 1'b1;
	always @(posedge clk)
		dsk_rst <= rst | ~&lane_locked;
	wire [2:0] sc;
	rx_deskew dsk (.clk(clk), .rst(dsk_rst), .w0(w[0]), .w1(w[1]), .w2(w[2]), .ctrl(wctrl),
		.s0(s0), .s1(s1), .s2(s2), .s_ctrl(sc), .locked(s_valid), .delays(delays), .relocks(relocks));

	// tap-side copy of the deskewed symbols, one clock later: rx_decode's
	// classification then starts from a register (timing), while the repeater
	// keeps taking s0..s2 straight from rx_deskew
	reg  [9:0] d_s0 = 10'd0, d_s1 = 10'd0, d_s2 = 10'd0;
	reg        d_valid = 1'b0;
	always @(posedge clk) begin
		d_s0 <= s0;  d_s1 <= s1;  d_s2 <= s2;
		d_valid <= s_valid;
	end
	wire [2:0] e_inv, e_disp;
	rx_decode dec (.clk(clk), .en(d_valid), .s0(d_s0), .s1(d_s1), .s2(d_s2), .de(tap_de), .hsync(tap_hsync),
		.vsync(tap_vsync), .rgb(tap_rgb), .isl(tap_isl), .isl_nib(tap_isl_nib), .isl_start(tap_isl_start),
		.hdmi_mode(tap_hdmi), .err_invalid(e_inv), .err_disp(e_disp));

	rx_mode_detect md (.clk(clk), .de(tap_de), .hsync(tap_hsync), .vsync(tap_vsync),
		.h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active),
		.h_pol(h_pol), .v_pol(v_pol), .interlaced(interlaced), .frames(frames));

	always @(posedge clk)
		err_any <= |e_inv;
	integer k;
	always @(posedge clk) begin
		for (k = 0; k < 3; k = k + 1) begin
			if (clr || rst) begin
				err_invalid[32*k +: 32] <= 0;
				err_disp[32*k +: 32] <= 0;
			end else begin
				if (e_inv[k] && ~&err_invalid[32*k +: 32])
					err_invalid[32*k +: 32] <= err_invalid[32*k +: 32] + 1;
				if (e_disp[k] && ~&err_disp[32*k +: 32])
					err_disp[32*k +: 32] <= err_disp[32*k +: 32] + 1;
			end
		end
	end
endmodule
