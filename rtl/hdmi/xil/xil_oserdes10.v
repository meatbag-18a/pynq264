// 10:1 DDR serialiser: OSERDESE2 master/slave pair. d[0] leaves first
// (TMDS is LSB first). clk_x5 = 5x clk_x1, from the same MMCM.
// rst must be held for a few clk_x1 cycles after the clocks are stable.
module xil_oserdes10 (
	input  wire       clk_x5,
	input  wire       clk_x1,
	input  wire       rst,
	input  wire [9:0] d,
	output wire       q
);
	wire s1, s2;
	OSERDESE2 #(
		.DATA_RATE_OQ("DDR"), .DATA_RATE_TQ("SDR"), .DATA_WIDTH(10),
		.SERDES_MODE("MASTER"), .TRISTATE_WIDTH(1),
		.TBYTE_CTL("FALSE"), .TBYTE_SRC("FALSE"), .INIT_OQ(1'b0), .SRVAL_OQ(1'b0)
	) m (
		.OQ(q), .OFB(), .TQ(), .TFB(), .SHIFTOUT1(), .SHIFTOUT2(), .TBYTEOUT(),
		.CLK(clk_x5), .CLKDIV(clk_x1),
		.D1(d[0]), .D2(d[1]), .D3(d[2]), .D4(d[3]),
		.D5(d[4]), .D6(d[5]), .D7(d[6]), .D8(d[7]),
		.TCE(1'b0), .OCE(1'b1), .TBYTEIN(1'b0), .RST(rst),
		.SHIFTIN1(s1), .SHIFTIN2(s2),
		.T1(1'b0), .T2(1'b0), .T3(1'b0), .T4(1'b0)
	);
	OSERDESE2 #(
		.DATA_RATE_OQ("DDR"), .DATA_RATE_TQ("SDR"), .DATA_WIDTH(10),
		.SERDES_MODE("SLAVE"), .TRISTATE_WIDTH(1),
		.TBYTE_CTL("FALSE"), .TBYTE_SRC("FALSE"), .INIT_OQ(1'b0), .SRVAL_OQ(1'b0)
	) s (
		.OQ(), .OFB(), .TQ(), .TFB(), .SHIFTOUT1(s1), .SHIFTOUT2(s2), .TBYTEOUT(),
		.CLK(clk_x5), .CLKDIV(clk_x1),
		.D1(1'b0), .D2(1'b0), .D3(d[8]), .D4(d[9]),
		.D5(1'b0), .D6(1'b0), .D7(1'b0), .D8(1'b0),
		.TCE(1'b0), .OCE(1'b1), .TBYTEIN(1'b0), .RST(rst),
		.SHIFTIN1(1'b0), .SHIFTIN2(1'b0),
		.T1(1'b0), .T2(1'b0), .T3(1'b0), .T4(1'b0)
	);
endmodule
