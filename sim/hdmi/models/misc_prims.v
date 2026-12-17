module IDELAYCTRL (input REFCLK, input RST, output RDY);
	assign RDY = ~RST;
endmodule
module IBUFDS (input I, input IB, output O);
	assign O = I;
endmodule
module IBUFDS_DIFF_OUT (input I, input IB, output O, output OB);
	assign O = I;
	assign OB = ~I;
endmodule
module OBUFDS (input I, output O, output OB);
	assign O = I;
	assign OB = ~I;
endmodule
module BUFG (input I, output O);
	assign O = I;
endmodule
module FDRE #(parameter [0:0] INIT = 1'b0) (input C, input CE, input R, input D, output reg Q);
	initial Q = INIT;
	always @(posedge C) if (R) Q <= 1'b0; else if (CE) Q <= D;
endmodule
module BUFIO (input I, output O);
	assign O = I;
endmodule
// BUFR: BYPASS passes I through; "N" (1..8) divides: the output rises on an input rising edge and
// is high for N/2 input periods (rounded down, at least 1), low for the rest. CLR (asynchronous)
// holds the output low and clears the divider; the first rising edge after CLR is the first
// input rising edge. CE is ignored (the wrapper ties it high). Every input rising edge counts,
// runt pulses included (an unclean input clock while CLR is low reaches the output).
module BUFR #(parameter BUFR_DIVIDE = "BYPASS", parameter SIM_DEVICE = "7SERIES")
	(input I, input CE, input CLR, output O);
	localparam integer N = (BUFR_DIVIDE == "BYPASS") ? 0 : BUFR_DIVIDE - "0";
	localparam integer H = (N / 2 > 0) ? N / 2 : 1;
	reg [3:0] c = 0;
	reg       q = 0;
	always @(posedge I or posedge CLR)
		if (CLR) begin
			c <= 0; q <= 1'b0;
		end else begin
			q <= (c < H);
			c <= (c == N - 1) ? 4'd0 : c + 4'd1;
		end
	// the divided output changes in the same time step as the input edge (zero delay, like the
	// BUFIO model), so a CLKDIV edge coincides with a CLK edge as on the matched silicon paths
	assign O = (N == 0) ? (I & ~CLR) : q;
endmodule
