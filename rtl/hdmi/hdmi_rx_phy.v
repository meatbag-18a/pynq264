// HDMI receive PHY: TMDS clock IBUFDS -> MMCM (x5 serial / x1 pixel clock)
// -> BUFGs; three data lanes IBUFDS_DIFF_OUT -> IDELAYE2 -> ISERDESE2 1:10.
// 1080p class (P720 = 0): 120..240 MHz in (VCO = 5 x Fin). 720p / 1080p30
// class (P720 = 1): 60..120 MHz in (VCO = 10 x Fin).
module hdmi_rx_phy #(
	parameter integer P720 = 0
) (
	input  wire        clk_p, clk_n,
	input  wire [2:0]  d_p, d_n,
	input  wire        mmcm_rst,
	output wire        clk_x5,
	output wire        clk_x1,
	output wire        locked,
	input  wire        rst,            // clk_x1 domain, for the ISERDESes
	input  wire [2:0]  dly_ld,
	input  wire [14:0] dly_tap,
	output wire [9:0]  raw0, raw1, raw2
);
	wire tclk, x5_u, x1_u;
	xil_tmds_ibuf ibc (.i_p(clk_p), .i_n(clk_n), .o(tclk));
	xil_mmcm #(.CLKIN_PERIOD(P720 ? 13.468 : 6.734), .DIVCLK(1), .MULT_F(P720 ? 10.0 : 5.0),
	           .DIV0_F(P720 ? 2.0 : 1.0), .DIV1(P720 ? 10 : 5), .DIV2(5))
		mm (.clkin(tclk), .rst(mmcm_rst), .clk0(x5_u), .clk1(x1_u), .clk2(), .locked(locked));
	xil_bufg b5 (.i(x5_u), .o(clk_x5));
	xil_bufg b1 (.i(x1_u), .o(clk_x1));

	wire [9:0] raw [0:2];
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : ln
		wire d, db;
		xil_tmds_ibuf_diffout ib (.i_p(d_p[i]), .i_n(d_n[i]), .o(d), .o_b(db));
		xil_iserdes10 is (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .din(d), .din_b(db),
			.dly_ld(dly_ld[i]), .dly_tap(dly_tap[5*i +: 5]), .q(raw[i]));
	end endgenerate
	assign raw0 = raw[0];
	assign raw1 = raw[1];
	assign raw2 = raw[2];
endmodule
