// Lane-to-lane deskew of the three aligned TMDS lanes. Each lane has a
// delay line of 0..7 words. The control-to-data transition (end of a
// control period: preamble -> guard band, or DE rising in DVI) happens on
// all lanes in the same pixel at the source, so the lanes' transition
// times give the delays. Locks after 8 consistent measurements; while
// locked, 4 misaligned transitions in a row (without an aligned one in
// between) unlock and re-measure.
// BUG (bench self-test, rx_chain: BENCH_PARAMS='{"BUG": 1}' sim/hdmi/run.py rx_chain):
// 1 the measured delays in reversed lane order.
module rx_deskew #(
	parameter integer BUG = 0
) (
	input  wire       clk,
	input  wire       rst,       // also held while any lane is unlocked
	input  wire [9:0] w0, w1, w2,
	input  wire [2:0] ctrl,      // per lane: word is a control token
	output wire [9:0] s0, s1, s2,
	output wire [2:0] s_ctrl,
	output reg        locked,
	output reg  [8:0] delays,    // {d2, d1, d0}
	output reg  [7:0] relocks    // saturating
);
	reg [10:0] dl0 [0:7], dl1 [0:7], dl2 [0:7];   // {ctrl, word}
	integer k;
	always @(posedge clk) begin
		dl0[0] <= {ctrl[0], w0};
		dl1[0] <= {ctrl[1], w1};
		dl2[0] <= {ctrl[2], w2};
		for (k = 1; k < 8; k = k + 1) begin
			dl0[k] <= dl0[k-1];
			dl1[k] <= dl1[k-1];
			dl2[k] <= dl2[k-1];
		end
	end
	assign {s_ctrl[0], s0} = dl0[delays[2:0]];
	assign {s_ctrl[1], s1} = dl1[delays[5:3]];
	assign {s_ctrl[2], s2} = dl2[delays[8:6]];

	// transitions on the undelayed lanes (dl*[0] vs dl*[1])
	wire [2:0] e = {dl2[1][10] & ~dl2[0][10], dl1[1][10] & ~dl1[0][10], dl0[1][10] & ~dl0[0][10]};
	reg  [2:0] s_ctrl_d;
	always @(posedge clk) s_ctrl_d <= s_ctrl;
	wire [2:0] se = s_ctrl_d & ~s_ctrl;      // transitions after deskew

	// measurement: window of 8 clocks opened by the first transition on
	// any lane; arrival times registered; evaluated over the next cycles
	// (measurements are rare, so the evaluation is pipelined for timing)
	reg  [2:0] e_r, se_r;
	always @(posedge clk) begin
		e_r  <= e;
		se_r <= se;
	end
	localparam M_IDLE = 0, M_WIN = 1, M_EVAL = 2, M_CMP = 3;
	reg [1:0]  mst;
	reg [2:0]  wcnt;
	reg [2:0]  seen;
	reg [2:0]  t0, t1, t2;
	reg [2:0]  tmax;
	reg [8:0]  dnew, cand;
	reg        all_seen;
	reg [3:0]  agree;
	reg [2:0]  miss;
	always @(posedge clk) begin
		if (rst) begin
			locked <= 0; mst <= M_IDLE; agree <= 0; miss <= 0; delays <= 0; seen <= 0;
		end else begin
			case (mst)
			M_IDLE: if (|e_r) begin
				mst  <= M_WIN;
				wcnt <= 3'd1;
				seen <= e_r;
				t0 <= 0; t1 <= 0; t2 <= 0;
				tmax <= 0;
			end
			M_WIN: begin
				wcnt <= wcnt + 3'd1;
				seen <= seen | e_r;
				if (e_r[0] && !seen[0]) t0 <= wcnt;
				if (e_r[1] && !seen[1]) t1 <= wcnt;
				if (e_r[2] && !seen[2]) t2 <= wcnt;
				if (|(e_r & ~seen)) tmax <= wcnt;    // wcnt rises: the last first transition is the max
				if (wcnt == 3'd7)
					mst <= M_EVAL;
			end
			M_EVAL: begin    // tmax tracked during the window, so the delays are registered here
				all_seen <= &seen;    // and M_CMP compares registers (timing), in the same clocks as before
				dnew <= BUG == 1 ? {tmax - t0, tmax - t1, tmax - t2} : {tmax - t2, tmax - t1, tmax - t0};
				mst  <= M_CMP;
			end
			default: begin   // M_CMP
				mst  <= M_IDLE;
				if (all_seen && !locked) begin
					if (dnew == cand) begin
						agree <= agree + 4'd1;
						if (agree == 4'd7) begin
							locked <= 1'b1;
							delays <= cand;
							miss <= 0;
						end
					end else begin
						agree <= 0;
						cand <= dnew;
					end
				end
			end
			endcase
			// while locked, transitions after deskew must coincide
			if (locked && |se_r) begin
				if (&se_r)
					miss <= 0;
				else begin
					miss <= miss + 3'd1;
					if (miss == 3'd3) begin
						locked <= 1'b0;
						agree  <= 0;
						if (relocks != 8'hff)
							relocks <= relocks + 8'd1;
					end
				end
			end
		end
	end
	initial relocks = 0;
endmodule
