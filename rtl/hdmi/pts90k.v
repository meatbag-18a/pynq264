// Shared 90 kHz PTS counter (Phase 4; video frames use it from Phase 5 on).
// Free-running 33-bit count (MPEG-2 PTS width, wraps after 26.5 h) from a
// stable local clock: a fractional accumulator adds INC per clock and ticks
// when it passes MOD, so the rate is exactly f_clk * INC / MOD with no
// long-term drift. 125 MHz sysclk: 90000 / 125e6 = 9 / 12500.
// `pts_gray` is a register (one bit changes per tick) for pts_sync in any
// other clock domain.
module pts90k #(
	parameter integer INC  = 9,
	parameter integer MOD  = 12500,
	parameter [32:0]  INIT = 33'd0      // benches: start near the wrap
) (
	input  wire        clk,
	output reg  [32:0] pts,
	output reg  [32:0] pts_gray,
	output reg         tick
);
	reg  [15:0] acc = 16'd0;
	wire [32:0] nxt = pts + 33'd1;
	initial begin
		pts = INIT;
		pts_gray = INIT ^ (INIT >> 1);
		tick = 1'b0;
	end
	always @(posedge clk) begin
		tick <= 1'b0;
		if (acc >= MOD - INC) begin
			acc      <= acc + INC - MOD;
			pts      <= nxt;
			pts_gray <= nxt ^ (nxt >> 1);
			tick     <= 1'b1;
		end else
			acc <= acc + INC;
	end
endmodule
