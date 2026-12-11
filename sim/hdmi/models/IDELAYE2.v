module IDELAYE2 #(
	parameter IDELAY_TYPE = "VAR_LOAD", parameter DELAY_SRC = "IDATAIN", parameter integer IDELAY_VALUE = 0,
	parameter HIGH_PERFORMANCE_MODE = "TRUE", parameter real REFCLK_FREQUENCY = 200.0,
	parameter SIGNAL_PATTERN = "DATA", parameter CINVCTRL_SEL = "FALSE", parameter PIPE_SEL = "FALSE"
) (
	input IDATAIN, output reg DATAOUT, input C, LD, input [4:0] CNTVALUEIN, output [4:0] CNTVALUEOUT,
	input CE, INC, LDPIPEEN, REGRST, DATAIN, CINVCTRL
);
	reg [4:0] tap = IDELAY_VALUE;
	assign CNTVALUEOUT = tap;
	initial DATAOUT = 0;
	always @(posedge C) if (LD) tap <= CNTVALUEIN;
	always @(IDATAIN) DATAOUT <= #(tap * 78 + 1) IDATAIN;
endmodule
