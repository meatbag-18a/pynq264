// pts90k + pts_sync: two counters (from 0 and from just below the 33-bit
// wrap), each crossed into a fast (148.5 MHz) and a slow (15 MHz) pixel
// clock. Checkers count CDC violations; the test reads them at the end.
module pts_tb #(
	parameter integer BUG = 0       // pts_sync broken variant
) (
	input  wire        clk_sys,
	input  wire        clk_a,          // ~148.5 MHz
	input  wire        clk_b,          // ~15 MHz
	output reg  [31:0] ncyc,           // sysclk edges since start
	output wire [32:0] pts0, pts1,     // source counters
	output wire [32:0] pa0, pb0, pa1, pb1,
	output reg  [15:0] err_gray,       // source Gray register changed > 1 bit
	output reg  [15:0] err_a, err_b,   // destination value not old/new source value, or stepped by != 0/1
	output reg  [7:0]  lag_a, lag_b,   // longest run of destination clocks with dest != source
	output reg  [31:0] wraps
);
	localparam [32:0] NEAR_WRAP = 33'h1ffffffff - 33'd500;
	wire [32:0] g0, g1;
	wire        t0, t1;
	pts90k #(.INIT(33'd0))     c0 (.clk(clk_sys), .pts(pts0), .pts_gray(g0), .tick(t0));
	pts90k #(.INIT(NEAR_WRAP)) c1 (.clk(clk_sys), .pts(pts1), .pts_gray(g1), .tick(t1));
	pts_sync #(.BUG(BUG)) sa0 (.clk(clk_a), .gray(g0), .pts(pa0));
	pts_sync #(.BUG(BUG)) sb0 (.clk(clk_b), .gray(g0), .pts(pb0));
	pts_sync #(.BUG(BUG)) sa1 (.clk(clk_a), .gray(g1), .pts(pa1));
	pts_sync #(.BUG(BUG)) sb1 (.clk(clk_b), .gray(g1), .pts(pb1));

	function integer pop33(input [32:0] x);
		integer k;
		begin
			pop33 = 0;
			for (k = 0; k < 33; k = k + 1) pop33 = pop33 + x[k];
		end
	endfunction

	reg [32:0] g0d = 0, g1d = NEAR_WRAP ^ (NEAR_WRAP >> 1), p1d = NEAR_WRAP;
	initial begin
		ncyc = 0; err_gray = 0; err_a = 0; err_b = 0; lag_a = 0; lag_b = 0; wraps = 0;
	end
	always @(posedge clk_sys) begin
		ncyc <= ncyc + 1;
		g0d <= g0; g1d <= g1; p1d <= pts1;
		if (pop33(g0 ^ g0d) > 1 || pop33(g1 ^ g1d) > 1) err_gray <= err_gray + 1;
		if (pts1 < p1d) wraps <= wraps + 1;
	end

	// destination checks (simulation only: compares with the source directly)
	reg [32:0] pa0d = 0, pb0d = 0, pa1d = 0, pb1d = 0;
	reg [7:0]  run_a = 0, run_b = 0;
	reg        arm_a = 0, arm_b = 0;     // skip the first clocks (synchroniser filling)
	reg [3:0]  ia = 0, ib = 0;
	function bad(input [32:0] d, input [32:0] dprev, input [32:0] src);
		bad = !((d == src || d == src - 33'd1) && (d == dprev || d == dprev + 33'd1));
	endfunction
	always @(posedge clk_a) begin
		pa0d <= pa0; pa1d <= pa1;
		if (ia != 4'hf) ia <= ia + 1; else arm_a <= 1;
		if (arm_a) begin
			if (bad(pa0, pa0d, pts0) || bad(pa1, pa1d, pts1)) err_a <= err_a + 1;
			run_a <= (pa0 != pts0 || pa1 != pts1) ? run_a + 1 : 0;
			if (run_a > lag_a) lag_a <= run_a;
		end
	end
	always @(posedge clk_b) begin
		pb0d <= pb0; pb1d <= pb1;
		if (ib != 4'hf) ib <= ib + 1; else arm_b <= 1;
		if (arm_b) begin
			if (bad(pb0, pb0d, pts0) || bad(pb1, pb1d, pts1)) err_b <= err_b + 1;
			run_b <= (pb0 != pts0 || pb1 != pts1) ? run_b + 1 : 0;
			if (run_b > lag_b) lag_b <= run_b;
		end
	end
endmodule
