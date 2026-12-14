// PTS (Gray-coded, from pts90k) into another clock domain: two flops, then
// Gray -> binary. Valid because the source register changes one bit per
// tick and ticks are thousands of destination clocks apart (90 kHz vs
// >= 15 MHz): a sample taken during a change is either the old or the new
// value. Output lags the source by 4-5 destination clocks.
//
// The decode (b[i] = XOR of s2[32:i]) is split over two registered stages
// (timing: as one stage, abc shared the prefix XORs into a ~10-LUT chain):
// stage 1 (gl) holds the suffix XOR of each bit within its 6-bit group, so
// gl at a group's lowest bit is that group's parity; stage 2 XORs gl[i] with
// the parities of the groups above (at most 5): one LUT6 per bit. Both
// stages work on one s2 sample, so the output is always a sampled value.
//
// BUG (bench self-test, sim/hdmi/run.py pts BENCH_PARAMS): 1 stage 2 leaves
// out the parity of the top group.
module pts_sync #(
	parameter integer BUG = 0
) (
	input  wire        clk,
	input  wire [32:0] gray,
	output reg  [32:0] pts
);
	localparam integer G = 6;              // group width
	(* ASYNC_REG = "TRUE" *) reg [32:0] s1 = 33'd0;
	(* ASYNC_REG = "TRUE" *) reg [32:0] s2 = 33'd0;
	reg [32:0] gl = 33'd0;                 // in-group suffix XOR (stage 1)
	integer i, j;
	reg [32:0] l, b;
	always @(*) begin
		for (i = 0; i < 33; i = i + 1) begin
			l[i] = 1'b0;
			for (j = i; j < (i / G + 1) * G && j < 33; j = j + 1)
				l[i] = l[i] ^ s2[j];
		end
		for (i = 0; i < 33; i = i + 1) begin
			b[i] = gl[i];
			for (j = (i / G + 1) * G; j < 33; j = j + G)
				if (!(BUG == 1 && j == 30))
					b[i] = b[i] ^ gl[j];
		end
	end
	initial pts = 33'd0;
	always @(posedge clk) begin
		s1  <= gray;
		s2  <= s1;
		gl  <= l;
		pts <= b;
	end
endmodule
