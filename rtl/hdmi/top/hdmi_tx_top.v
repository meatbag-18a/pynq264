// Phase 1 board top: 1080p60 (or 720p60) colour bars + moving box + 1 kHz
// tone on HDMI OUT. Clocks: sysclk 125 MHz -> MMCM 135 MHz -> MMCM
// 742.5/148.5 MHz (or 371.25/74.25), all integer ratios.
// LEDs: 0 heartbeat (pixel clock, 1 Hz), 1 MMCMs locked, 2 sink HPD pin
// (raw level), 3 sysclk heartbeat.
module hdmi_tx_top #(
	parameter integer P720 = 0
) (
	input  wire       sysclk,
	input  wire       hdmi_out_hpd,
	output wire       hdmi_out_clk_p, hdmi_out_clk_n,
	output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	output wire [3:0] led
);
	wire c135_u, c135, l1, x5_u, x1_u, x5, x1, l2;
	xil_mmcm #(.CLKIN_PERIOD(8.0), .DIVCLK(5), .MULT_F(27.0), .DIV0_F(5.0), .DIV1(5), .DIV2(5))
		m1 (.clkin(sysclk), .rst(1'b0), .clk0(c135_u), .clk1(), .clk2(), .locked(l1),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b1 (.i(c135_u), .o(c135));
	xil_mmcm #(.CLKIN_PERIOD(7.407), .DIVCLK(2), .MULT_F(11.0),
	           .DIV0_F(P720 ? 2.0 : 1.0), .DIV1(P720 ? 10 : 5), .DIV2(5))
		m2 (.clkin(c135), .rst(~l1), .clk0(x5_u), .clk1(x1_u), .clk2(), .locked(l2),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b2 (.i(x5_u), .o(x5));
	xil_bufg b3 (.i(x1_u), .o(x1));

	wire rst;
	reset_sync rs (.clk(x1), .arst(~l2), .rst(rst));

	wire [9:0] q0, q1, q2;
	generate if (P720) begin : g720
		hdmi_tx_core #(.H_ACT(1280), .H_FP(110), .H_SYNC(40), .H_BP(220),
		               .V_ACT(720), .V_FP(5), .V_SYNC(5), .V_BP(20), .VIC(4),
		               .ACR_N(6144), .ACR_CTS(74250), .ACC_INC(8), .ACC_MOD(12375))
			core (.clk(x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	end else begin : g1080
		hdmi_tx_core core (.clk(x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2));
	end endgenerate

	hdmi_tx_phy phy (.clk_x5(x5), .clk_x1(x1), .rst(rst), .q0(q0), .q1(q1), .q2(q2),
		.clk_p(hdmi_out_clk_p), .clk_n(hdmi_out_clk_n), .d_p(hdmi_out_data_p), .d_n(hdmi_out_data_n));

	reg [27:0] hb_px = 0, hb_sys = 0;
	always @(posedge x1) hb_px <= (hb_px == (P720 ? 74250000 : 148500000) / 2 - 1) ? 28'd0 : hb_px + 1;
	reg led0 = 0;
	always @(posedge x1) if (hb_px == 0) led0 <= ~led0;
	always @(posedge sysclk) hb_sys <= hb_sys + 1;
	assign led = {hb_sys[26], hdmi_out_hpd, l1 & l2, led0};
endmodule
