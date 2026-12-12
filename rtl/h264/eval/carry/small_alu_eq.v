// Operators that alumacc turns into $alu, for equiv_opt over small_alu_map.v (README).
module small_alu_eq (
	input [3:0] a, b, input signed [5:0] sa, sb, input [7:0] c, input ci,
	output [4:0] y0, output [3:0] y1, output y2, y3, y4, y5,
	output signed [6:0] y6, output [7:0] y7, output y8, output [2:0] y9
);
	assign y0 = a + b;
	assign y1 = a - b;
	assign y2 = a < b;
	assign y3 = sa >= sb;
	assign y4 = c > 8'd37;
	assign y5 = sa < -6'sd3;
	assign y6 = sa - sb + ci;
	assign y7 = c + 8'd1;
	assign y8 = a == b + 4'd1;
	assign y9 = a[2:0] + 3'd5;
endmodule
