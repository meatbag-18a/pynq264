module ISERDESE2 #(
	parameter DATA_RATE = "DDR", parameter integer DATA_WIDTH = 10, parameter INTERFACE_TYPE = "NETWORKING",
	parameter IOBDELAY = "NONE", parameter integer NUM_CE = 1, parameter SERDES_MODE = "MASTER",
	parameter OFB_USED = "FALSE", parameter DYN_CLKDIV_INV_EN = "FALSE", parameter DYN_CLK_INV_EN = "FALSE"
) (
	input D, DDLY, CLK, CLKB, CLKDIV, CE1, CE2, RST, BITSLIP,
	output Q1, Q2, Q3, Q4, Q5, Q6, Q7, Q8,
	output SHIFTOUT1, SHIFTOUT2, input SHIFTIN1, SHIFTIN2,
	input OCLK, OCLKB, CLKDIVP, DYNCLKDIVSEL, DYNCLKSEL, OFB, output O
);
	wire din = (IOBDELAY == "IFD" || IOBDELAY == "BOTH") ? DDLY : D;
	reg [9:0] hist = 0;    // hist[0] = newest bit
	reg [9:0] word = 0;
	always @(posedge CLK)  hist <= {hist[8:0], din};
	always @(posedge CLKB) hist <= {hist[8:0], din};
	// capture just after the CLK edge that coincides with CLKDIV (avoids a
	// simulation race; silicon has a fixed internal pipeline instead)
	always @(posedge CLKDIV) #1 word <= hist;
	generate if (SERDES_MODE == "MASTER") begin : m
		assign {Q8, Q7, Q6, Q5, Q4, Q3, Q2, Q1} = word[7:0];   // Q1 newest
		assign SHIFTOUT1 = word[9];   // oldest
		assign SHIFTOUT2 = word[8];
		assign {Q3_s, Q4_s} = 2'b00;
	end endgenerate
	wire Q3_s, Q4_s;
	generate if (SERDES_MODE == "SLAVE") begin : s
		assign Q4 = SHIFTIN1;   // earliest bit of the word
		assign Q3 = SHIFTIN2;
		assign {Q1, Q2, Q5, Q6, Q7, Q8} = 6'd0;
		assign SHIFTOUT1 = 1'b0;
		assign SHIFTOUT2 = 1'b0;
	end endgenerate
	assign O = din;
endmodule
