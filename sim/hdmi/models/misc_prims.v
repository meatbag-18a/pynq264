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
