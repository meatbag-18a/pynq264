// 1:10 DDR deserialiser with a variable input delay: IDELAYE2 (VAR_LOAD)
// -> ISERDESE2 master/slave pair. q is not word-aligned; the fabric
// gearbox (rx_lane_align) picks the symbol boundary. Bit order: q[0] is
// the earliest bit received (the ISERDESE2 puts the first bit on the
// highest Q of the slave), so q matches the TMDS LSB-first order.
// An IDELAYCTRL (xil_idelayctrl) with a 200 MHz reference must be present.
module xil_iserdes10 (
	input  wire       clk_x5,
	input  wire       clk_x1,
	input  wire       rst,
	input  wire       din,       // from the IBUFDS_DIFF_OUT O (P leg)
	input  wire       din_b,     // from its OB (N leg): placement anchor only
	input  wire       dly_ld,    // load dly_tap (clk_x1 domain)
	input  wire [4:0] dly_tap,
	output wire [9:0] q
);
	wire ddly, s1, s2;
	wire [8:1] mq;
	wire [4:3] sq;
	IDELAYE2 #(
		.IDELAY_TYPE("VAR_LOAD"), .DELAY_SRC("IDATAIN"), .IDELAY_VALUE(0),
		.HIGH_PERFORMANCE_MODE("TRUE"), .REFCLK_FREQUENCY(200.0),
		.SIGNAL_PATTERN("DATA"), .CINVCTRL_SEL("FALSE"), .PIPE_SEL("FALSE")
	) dly (
		.IDATAIN(din), .DATAOUT(ddly), .C(clk_x1), .LD(dly_ld),
		.CNTVALUEIN(dly_tap), .CNTVALUEOUT(), .CE(1'b0), .INC(1'b0),
		.LDPIPEEN(1'b0), .REGRST(1'b0), .DATAIN(1'b0), .CINVCTRL(1'b0)
	);
	ISERDESE2 #(
		.DATA_RATE("DDR"), .DATA_WIDTH(10), .INTERFACE_TYPE("NETWORKING"),
		.IOBDELAY("IFD"), .NUM_CE(1), .SERDES_MODE("MASTER"), .OFB_USED("FALSE"),
		.DYN_CLKDIV_INV_EN("FALSE"), .DYN_CLK_INV_EN("FALSE")
	) m (
		.D(), .DDLY(ddly), .CLK(clk_x5), .CLKB(~clk_x5), .CLKDIV(clk_x1),
		.CE1(1'b1), .CE2(1'b1), .RST(rst), .BITSLIP(1'b0),
		.Q1(mq[1]), .Q2(mq[2]), .Q3(mq[3]), .Q4(mq[4]),
		.Q5(mq[5]), .Q6(mq[6]), .Q7(mq[7]), .Q8(mq[8]),
		.SHIFTOUT1(s1), .SHIFTOUT2(s2), .SHIFTIN1(1'b0), .SHIFTIN2(1'b0),
		.OCLK(1'b0), .OCLKB(1'b0), .CLKDIVP(), .DYNCLKDIVSEL(),
		.DYNCLKSEL(), .OFB(), .O()
	);
	ISERDESE2 #(
		.DATA_RATE("DDR"), .DATA_WIDTH(10), .INTERFACE_TYPE("NETWORKING"),
		.IOBDELAY("NONE"), .NUM_CE(1), .SERDES_MODE("SLAVE"), .OFB_USED("FALSE"),
		.DYN_CLKDIV_INV_EN("FALSE"), .DYN_CLK_INV_EN("FALSE")
	) s (
		// D is ignored by a 1:10 slave (data comes over SHIFTIN); it is
		// connected only so nextpnr binds the slave to the N-side ILOGIC.
		.D(din_b), .DDLY(), .CLK(clk_x5), .CLKB(~clk_x5), .CLKDIV(clk_x1),
		.CE1(1'b1), .CE2(1'b1), .RST(rst), .BITSLIP(1'b0),
		.Q1(), .Q2(), .Q3(sq[3]), .Q4(sq[4]), .Q5(), .Q6(), .Q7(), .Q8(),
		.SHIFTOUT1(), .SHIFTOUT2(), .SHIFTIN1(s1), .SHIFTIN2(s2),
		.OCLK(1'b0), .OCLKB(1'b0), .CLKDIVP(), .DYNCLKDIVSEL(),
		.DYNCLKSEL(), .OFB(), .O()
	);
	// earliest bit = slave Q4, then slave Q3, master Q8 ... master Q1 (latest)
	assign q = {mq[1], mq[2], mq[3], mq[4], mq[5], mq[6], mq[7], mq[8], sq[3], sq[4]};
endmodule
