// Place-and-route harness for timing/resource evaluation of
// h264_intra_core (Phase 6). Not a functional design: an LFSR drives the
// core's inputs and all outputs are XOR-reduced to one pin, so nothing is
// optimised away. CLK and CLK2 share one clock, so every path is timed at
// the CLK2 period (conservative for the CLK-only CAVLC/tobytes paths, which
// really get two CLK2 periods).
module h264_timing_top (
	input  wire clk,	// PYNQ-Z1 sysclk pin
	output reg  led
);
	reg [40:0] lfsr = 41'h1;
	always @(posedge clk)
		lfsr <= {lfsr[39:0], lfsr[40] ^ lfsr[37]};

	wire i4_ready, cc_ready, xdone, tstrobe, tdone, fbs, fbcs;
	wire [7:0]  tbyte;
	wire [31:0] feedb;

	h264_intra_core core (
		.CLK(clk), .CLK2(clk),
		.NEWSLICE(lfsr[0] & lfsr[1] & lfsr[2] & lfsr[3]),
		.NEWLINE(lfsr[4] & lfsr[5] & lfsr[6]),
		.QP(lfsr[12:7]),
		.ALIGN_VALID(lfsr[13] & lfsr[14] & lfsr[15]),
		.XBUFFER_DONE(xdone),
		.INTRA4X4_READYI(i4_ready), .INTRA4X4_STROBEI(lfsr[16]), .INTRA4X4_DATAI(lfsr[40:9]),
		.INTRA8X8CC_READYI(cc_ready), .INTRA8X8CC_STROBEI(lfsr[17]), .INTRA8X8CC_DATAI(lfsr[38:7]),
		.TOBYTES_BYTE(tbyte), .TOBYTES_STROBE(tstrobe), .TOBYTES_DONE(tdone),
		.RECON_FBSTROBE(fbs), .RECON_FBCSTROBE(fbcs), .RECON_FEEDB(feedb)
	);

	always @(posedge clk)
		led <= ^{i4_ready, cc_ready, xdone, tstrobe, tdone, fbs, fbcs, tbyte, feedb};
endmodule
