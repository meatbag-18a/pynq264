// CRC-32 (IEEE, reflected, 0x04C11DB7) of the active pixels of each frame,
// fed 24 bits {r, g, b} per DE clock (b first, LSB first), and the number
// of data islands in the frame. Latched at the vsync leading edge (vsync
// active level given by v_pol). A capture-tap consumer for diagnostics.
module frame_crc (
	input  wire        clk,
	input  wire        de,
	input  wire [23:0] rgb,
	input  wire        vsync,
	input  wire        v_pol,
	input  wire        isl_start,
	output reg  [31:0] crc,
	output reg  [15:0] islands
);
	function [31:0] crc24;
		input [31:0] c;
		input [23:0] d;
		integer j;
		reg [31:0] x;
		begin
			x = c;
			for (j = 0; j < 24; j = j + 1)
				x = (x >> 1) ^ ((x[0] ^ d[j]) ? 32'hEDB88320 : 32'd0);
			crc24 = x;
		end
	endfunction
	reg [31:0] acc = 32'hffffffff;
	reg [15:0] icnt = 0;
	reg vs_d = 0;
	wire vs_act = vsync ~^ v_pol;
	always @(posedge clk) begin
		vs_d <= vs_act;
		if (vs_act && !vs_d) begin
			crc     <= ~acc;
			islands <= icnt;
			acc     <= 32'hffffffff;
			icnt    <= 0;
		end else begin
			if (de)
				acc <= crc24(acc, {rgb[7:0], rgb[15:8], rgb[23:16]});
			if (isl_start)
				icnt <= icnt + 16'd1;
		end
	end
endmodule
