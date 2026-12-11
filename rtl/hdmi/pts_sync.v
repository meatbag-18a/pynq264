// PTS (Gray-coded, from pts90k) into another clock domain: two flops, then
// Gray -> binary. Valid because the source register changes one bit per
// tick and ticks are thousands of destination clocks apart (90 kHz vs
// >= 15 MHz): a sample taken during a change is either the old or the new
// value. Output lags the source by 3-4 destination clocks.
module pts_sync (
	input  wire        clk,
	input  wire [32:0] gray,
	output reg  [32:0] pts
);
	(* ASYNC_REG = "TRUE" *) reg [32:0] s1 = 33'd0;
	(* ASYNC_REG = "TRUE" *) reg [32:0] s2 = 33'd0;
	integer i;
	reg [32:0] b;
	always @(*)
		for (i = 0; i < 33; i = i + 1)
			b[i] = ^(s2 >> i);
	initial pts = 33'd0;
	always @(posedge clk) begin
		s1  <= gray;
		s2  <= s1;
		pts <= b;
	end
endmodule
