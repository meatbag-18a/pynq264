// GH-3 reproducer: Verilog instantiating vendored VHDL entities loaded with
// `ghdl -read` (one with a generic override, one without).
module ghdl_read_wrap (input clk, input en, input [15:0] x, output v1, output [15:0] y1, output v2, output [11:0] z);
	wire dcco;
	h264dctransform #(.TOGETHER(1)) dct (.CLK2(clk), .RESET(1'b0), .ENABLE(en), .XXIN(x), .VALID(v1), .YYOUT(y1), .READYO(1'b1));
	h264quantise q (.CLK(clk), .ENABLE(en), .QP(6'd28), .DCCI(1'b0), .YNIN(x), .ZOUT(z), .DCCO(dcco), .VALID(v2));
endmodule
