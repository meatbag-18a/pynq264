// Primitive spike (Phase 0 §3): MMCM cascade 125 -> 135 -> 742.5/148.5,
// OSERDESE2 10:1 pairs on HDMI OUT, IDELAYE2 + ISERDESE2 1:10 on HDMI IN
// clocked from the recovered TMDS clock, IDELAYCTRL, BSCANE2.
module spike_top (
	input  wire       sysclk,
	input  wire       hdmi_in_clk_p, hdmi_in_clk_n,
	input  wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire       hdmi_out_clk_p, hdmi_out_clk_n,
	output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	output wire [3:0] led
);
	wire c135_u, c135, l1, x5_u, x1_u, x5, x1, l2, c200_u, c200, l3;
	xil_mmcm #(.CLKIN_PERIOD(8.0), .DIVCLK(5), .MULT_F(27.0), .DIV0_F(5.0), .DIV1(5), .DIV2(5))
		m1 (.clkin(sysclk), .rst(1'b0), .clk0(c135_u), .clk1(), .clk2(), .locked(l1),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b1 (.i(c135_u), .o(c135));
	xil_mmcm #(.CLKIN_PERIOD(7.407), .DIVCLK(2), .MULT_F(11.0), .DIV0_F(1.0), .DIV1(5), .DIV2(5))
		m2 (.clkin(c135), .rst(~l1), .clk0(x5_u), .clk1(x1_u), .clk2(), .locked(l2),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b2 (.i(x5_u), .o(x5));
	xil_bufg b3 (.i(x1_u), .o(x1));

	reg [9:0] cnt = 0;
	always @(posedge x1) cnt <= cnt + 1;
	wire [3:0] oq;
	xil_oserdes10 os0 (.clk_x5(x5), .clk_x1(x1), .rst(~l2), .d(10'b0000011111), .q(oq[3]));
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : g
		xil_oserdes10 os (.clk_x5(x5), .clk_x1(x1), .rst(~l2), .d(cnt ^ i), .q(oq[i]));
		xil_tmds_obuf ob (.i(oq[i]), .o_p(hdmi_out_data_p[i]), .o_n(hdmi_out_data_n[i]));
	end endgenerate
	xil_tmds_obuf obc (.i(oq[3]), .o_p(hdmi_out_clk_p), .o_n(hdmi_out_clk_n));

	// RX
	wire rclk, rx5_u, rx1_u, rx5, rx1, rl;
	xil_tmds_ibuf ibc (.i_p(hdmi_in_clk_p), .i_n(hdmi_in_clk_n), .o(rclk));
	xil_mmcm #(.CLKIN_PERIOD(6.734), .DIVCLK(1), .MULT_F(5.0), .DIV0_F(1.0), .DIV1(5), .DIV2(5))
		mr (.clkin(rclk), .rst(1'b0), .clk0(rx5_u), .clk1(rx1_u), .clk2(), .locked(rl),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b4 (.i(rx5_u), .o(rx5));
	xil_bufg b5 (.i(rx1_u), .o(rx1));
	xil_mmcm #(.CLKIN_PERIOD(8.0), .DIVCLK(1), .MULT_F(8.0), .DIV0_F(5.0), .DIV1(5), .DIV2(5))
		m3 (.clkin(sysclk), .rst(1'b0), .clk0(c200_u), .clk1(), .clk2(), .locked(l3),
			.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_bufg b6 (.i(c200_u), .o(c200));
	wire rdy;
	xil_idelayctrl idc (.refclk(c200), .rst(~l3), .rdy(rdy));
	reg [4:0] tap = 0;
	reg [29:0] acc;
	generate for (i = 0; i < 3; i = i + 1) begin : r
		wire d, db;
		wire [9:0] q;
		xil_tmds_ibuf_diffout ib (.i_p(hdmi_in_data_p[i]), .i_n(hdmi_in_data_n[i]), .o(d), .o_b(db));
		xil_iserdes10 is (.clk_x5(rx5), .clk_x1(rx1), .rst(~rl), .din(d), .din_b(db), .dly_ld(cnt[3]), .dly_tap(tap), .q(q));
		always @(posedge rx1) acc[i*10 +: 10] <= q;
	end endgenerate
	always @(posedge rx1) tap <= tap + acc[0];
	wire [255:0] ctrl;
	xil_bscan #(.W(32)) js (.status({acc, rdy, rl}), .ctrl(), .ctrl_toggle());
	assign led = {^acc, rdy, rl, l2};
endmodule
