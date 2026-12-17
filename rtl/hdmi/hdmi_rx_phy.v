// HDMI receive PHY: TMDS clock IBUFDS -> MMCM (x5 serial / x1 pixel clock)
// -> BUFGs; three data lanes IBUFDS_DIFF_OUT -> IDELAYE2 -> ISERDESE2 1:10.
// The MMCM's static configuration is class INIT_CLASS (0: 120..240 MHz in, VCO = 5 x Fin);
// rx_clock_ctrl reprograms it over the DRP for 15..240 MHz. tclk_tog toggles every 8 raw
// TMDS clock cycles (BUFG'd copy of the input clock), for frequency measurement.
module hdmi_rx_phy #(
	parameter integer INIT_CLASS = 0,
	parameter         MMCM_BW    = "OPTIMIZED"    // MMCM BANDWIDTH (rx_clock_ctrl's DRP table must match)
) (
	input  wire        clk_p, clk_n,
	input  wire [2:0]  d_p, d_n,
	input  wire        mmcm_rst,
	output wire        clk_x5,
	output wire        clk_x1,
	output wire        locked,
	output reg         tclk_tog,
	output wire        tclk_buf,       // BUFG'd raw TMDS clock (the TX clean-up PLL's input)
	input  wire        dclk,
	input  wire        den,
	input  wire        dwe,
	input  wire [6:0]  daddr,
	input  wire [15:0] di,
	output wire [15:0] dout,
	output wire        drdy,
	input  wire        rst,            // clk_x1 domain, for the ISERDESes
	input  wire [2:0]  dly_ld,
	input  wire [14:0] dly_tap,
	output wire [9:0]  raw0, raw1, raw2
);
	wire tclk, x5_u, x1_u;
	xil_tmds_ibuf ibc (.i_p(clk_p), .i_n(clk_n), .o(tclk));
	localparam integer M = 5 << INIT_CLASS;     // 5, 10, 20, 40
	xil_mmcm #(.CLKIN_PERIOD(6.734 * (1 << INIT_CLASS)), .DIVCLK(1), .MULT_F(M),
	           .DIV0_F(1 << INIT_CLASS), .DIV1(M), .DIV2(5), .BANDWIDTH(MMCM_BW))
		mm (.clkin(tclk), .rst(mmcm_rst), .clk0(x5_u), .clk1(x1_u), .clk2(), .locked(locked),
		    .dclk(dclk), .den(den), .dwe(dwe), .daddr(daddr), .di(di), .dout(dout), .drdy(drdy));
	wire tclk_g;
	xil_bufg bt (.i(tclk), .o(tclk_g));
	assign tclk_buf = tclk_g;
	reg [2:0] tdiv = 0;
	initial tclk_tog = 0;
	always @(posedge tclk_g) begin
		tdiv <= tdiv + 3'd1;
		if (tdiv == 3'd7)
			tclk_tog <= ~tclk_tog;
	end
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
