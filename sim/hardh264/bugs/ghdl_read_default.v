// GH-3 reproducer (b): a VHDL entity with a generic, loaded with `ghdl -read`
// and instantiated from Verilog WITHOUT overriding the generic.
module ghdl_read_default (input clk, input en, input [15:0] x, output v, output [15:0] y);
	h264dctransform dct (.CLK2(clk), .RESET(1'b0), .ENABLE(en), .XXIN(x), .VALID(v), .YYOUT(y), .READYO(1'b1));
endmodule
