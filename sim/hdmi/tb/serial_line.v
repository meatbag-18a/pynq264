// Serial lane model: fixed skew, plus a FUZZ ps window after every
// transition in which the receiver sees a random level (closes the eye
// from 673 ps to 673 - FUZZ ps).
module serial_line #(parameter integer SKEW = 0, parameter integer FUZZ = 200, parameter integer SEED = 1) (
	input  wire i,
	output reg  o
);
	integer seed = SEED;
	reg r;
	initial o = 0;
	always @(i) begin
		r = $random(seed);
		o <= #(SKEW) r;
		o <= #(SKEW + FUZZ) i;
	end
endmodule
