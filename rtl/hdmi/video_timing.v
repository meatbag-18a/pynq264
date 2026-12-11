// CEA-861 style progressive video timing. x/y count the whole raster
// (0..H_TOTAL-1, 0..V_TOTAL-1); active video is x < H_ACT, y < V_ACT.
// Vsync edges coincide with the hsync leading edge (progressive formats).
// All outputs are registered and mutually consistent.
module video_timing #(
	parameter integer H_ACT = 1920, H_FP = 88, H_SYNC = 44, H_BP = 148,
	parameter integer V_ACT = 1080, V_FP = 4,  V_SYNC = 5,  V_BP = 36,
	parameter integer H_POL = 1, V_POL = 1   // 1 = sync pulses high
) (
	input  wire        clk,
	input  wire        rst,
	output reg  [11:0] x,
	output reg  [11:0] y,
	output reg         de,
	output reg         hs,      // active-high internally; polarity at the encoder input
	output reg         vs,
	output reg         next_line_active   // line y+1 has active video
);
	localparam integer H_TOTAL = H_ACT + H_FP + H_SYNC + H_BP;
	localparam integer V_TOTAL = V_ACT + V_FP + V_SYNC + V_BP;
	localparam integer HS0 = H_ACT + H_FP, HS1 = H_ACT + H_FP + H_SYNC;
	localparam integer VS0 = V_ACT + V_FP, VS1 = V_ACT + V_FP + V_SYNC;

	wire [11:0] xn = (x == H_TOTAL - 1) ? 12'd0 : x + 12'd1;
	wire [11:0] yn = (x == H_TOTAL - 1) ? ((y == V_TOTAL - 1) ? 12'd0 : y + 12'd1) : y;
	wire vs_n = ((yn > VS0) || (yn == VS0 && xn >= HS0)) && ((yn < VS1) || (yn == VS1 && xn < HS0));
	wire [11:0] yn1 = (yn == V_TOTAL - 1) ? 12'd0 : yn + 12'd1;

	always @(posedge clk) begin
		if (rst) begin
			x <= 0; y <= 0; de <= 0; hs <= 0; vs <= 0; next_line_active <= 0;
		end else begin
			x  <= xn;
			y  <= yn;
			de <= (xn < H_ACT) && (yn < V_ACT);
			hs <= (xn >= HS0) && (xn < HS1);
			vs <= vs_n;
			next_line_active <= yn1 < V_ACT;
		end
	end
endmodule
