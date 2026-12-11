// Test pattern: 8 colour bars (top 2/3), a grey ramp (bottom 1/3), and a
// 64x64 white box moving 4 pixels per frame to make dropped or repeated
// frames visible. Combinational in x/y; the caller registers the output.
module test_pattern #(
	parameter integer H_ACT = 1920,
	parameter integer V_ACT = 1080
) (
	input  wire        clk,
	input  wire [11:0] x,
	input  wire [11:0] y,
	input  wire        frame_tick,   // one pulse per frame
	output reg  [23:0] rgb           // {r, g, b}
);
	localparam integer BAR = H_ACT / 8;
	localparam integer RAMP_MUL = (256 * 256) / H_ACT;
	localparam integer BOX = (H_ACT >= 256) ? 64 : 4;
	localparam integer BOX_Y = V_ACT / 2 - BOX / 2;

	reg [11:0] bx = 0;
	always @(posedge clk)
		if (frame_tick)
			bx <= (bx + 4 >= H_ACT - BOX) ? 12'd0 : bx + 12'd4;

	wire [19:0] ramp_p = x * RAMP_MUL;
	wire [7:0]  ramp = ramp_p[15:8];
	wire in_box = (x >= bx) && (x < bx + BOX) && (y >= BOX_Y) && (y < BOX_Y + BOX);
	wire [2:0] bar = (x < BAR) ? 3'd0 : (x < 2*BAR) ? 3'd1 : (x < 3*BAR) ? 3'd2 : (x < 4*BAR) ? 3'd3 :
	                 (x < 5*BAR) ? 3'd4 : (x < 6*BAR) ? 3'd5 : (x < 7*BAR) ? 3'd6 : 3'd7;
	always @(*) begin
		if (in_box)
			rgb = 24'hffffff;
		else if (y >= (V_ACT * 2) / 3)
			rgb = {ramp, ramp, ramp};
		else case (bar)   // white, yellow, cyan, green, magenta, red, blue, black (75 %)
			3'd0: rgb = 24'hbfbfbf;
			3'd1: rgb = 24'hbfbf00;
			3'd2: rgb = 24'h00bfbf;
			3'd3: rgb = 24'h00bf00;
			3'd4: rgb = 24'hbf00bf;
			3'd5: rgb = 24'hbf0000;
			3'd6: rgb = 24'h0000bf;
			default: rgb = 24'h000000;
		endcase
	end
endmodule
