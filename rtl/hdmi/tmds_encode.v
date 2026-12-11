// One TMDS channel encoder: DVI video (8b/10b with running disparity),
// control tokens, TERC4 data-island symbols and guard bands.
// Fixed latency of 2 clocks for every mode, so the three channels and the
// sync/control inputs stay aligned. In data-island guard bands channel 0
// sends TERC4 of `terc` (the scheduler supplies {1,1,vsync,hsync}).
module tmds_encode #(
	parameter integer CHANNEL = 0
) (
	input  wire       clk,
	input  wire [2:0] mode,
	input  wire [7:0] d,
	input  wire [1:0] c,
	input  wire [3:0] terc,
	output reg  [9:0] q
);
	`include "tmds_fn.vh"

	reg [2:0] mode1;
	reg [9:0] other1;   // the symbol for every non-video mode
	reg [8:0] qm1;
	reg [3:0] n1q;
	reg signed [5:0] cnt = 0;

	wire [8:0] qm_w = tmds_qm(d);

	always @(posedge clk) begin
		mode1 <= mode;
		qm1   <= qm_w;
		n1q   <= popcount8(qm_w[7:0]);
		case (mode)
			M_ISLAND: other1 <= terc4(terc);
			M_VGUARD: other1 <= (CHANNEL == 1) ? GUARD_VID_1 : GUARD_VID_02;
			M_DGUARD: other1 <= (CHANNEL == 0) ? terc4(terc) : GUARD_DATA;
			default:  other1 <= tmds_ctrl(c);
		endcase
	end

	// Stage 2: DC balancing
	wire signed [5:0] diff = $signed({2'b00, n1q, 1'b0}) - 6'sd8;  // n1 - n0
	reg  signed [5:0] cnt_n;
	reg  [9:0] qv;
	always @(*) begin
		if (cnt == 0 || n1q == 4) begin
			qv    = {~qm1[8], qm1[8], qm1[8] ? qm1[7:0] : ~qm1[7:0]};
			cnt_n = qm1[8] ? cnt + diff : cnt - diff;
		end else if ((cnt > 0 && n1q > 4) || (cnt < 0 && n1q < 4)) begin
			qv    = {1'b1, qm1[8], ~qm1[7:0]};
			cnt_n = cnt + $signed({4'b0, qm1[8], 1'b0}) - diff;
		end else begin
			qv    = {1'b0, qm1[8], qm1[7:0]};
			cnt_n = cnt - $signed({4'b0, ~qm1[8], 1'b0}) + diff;
		end
	end

	always @(posedge clk) begin
		if (mode1 == M_VIDEO) begin
			q   <= qv;
			cnt <= cnt_n;
		end else begin
			q   <= other1;
			cnt <= 0;
		end
	end
endmodule
