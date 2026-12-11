// Two-flop synchroniser for slow single-bit levels.
module sync_bits #(parameter integer W = 1) (
	input  wire         clk,
	input  wire [W-1:0] d,
	output wire [W-1:0] q
);
	reg [W-1:0] s1 = 0, s2 = 0;
	always @(posedge clk) begin
		s1 <= d;
		s2 <= s1;
	end
	assign q = s2;
endmodule
