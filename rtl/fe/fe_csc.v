// Mode A video front end, colour conversion (pixel clock): tap pixels -> YCbCr 4:4:4
// 8-bit, BT.709. Definitions and coefficient sets: rtl/fe/gen_csc.py (fe_csc_coef.vh);
// bit-exact model: sim/fe/models/fe_model.py (unpack, csc).
//
// 1. Unpack to 12-bit (in0, in1, in2) = (R, G, B) or (Cr, Y, Cb). 4:4:4 formats: the three
//    TMDS channels << 4. YCbCr 4:2:2 (is422): Y = {ch1, ch0[3:0]}, C = {ch2, ch0[7:4]}, Cb
//    on even pixels and Cr on odd ones; the chroma pair applies to the even pixel, the odd
//    pixel gets the mean of its pair and the next (the pair itself at the end of a line).
//    Pixels of a line arrive on consecutive clocks, so the two pixels of look-ahead are
//    the two pipeline stages behind.
// 2. Matrix: per output three chained multiply-adds (p <= a * k + c, one DSP48E1 each with
//    A/B, M and P registers), the second and third input delayed by one and two clocks;
//    then >> 20 and clamp to 0..255.
// Coefficients: the twelve sets are in a 256 x 32 ROM (block RAM). The set `sel_req` is
// loaded, one word per clock, into two shift chains (3 offsets, 9 coefficients) whenever
// it differs from the set held and `hold` has been low for 16 clocks (no pixel of a
// captured frame is in the pipeline then). sel / ready tell fe_frame what is loaded; it
// captures a frame only with the right set complete.
// Latency: 10 clocks from i_* to o_*; the markers travel with the pixel.
`default_nettype none
module fe_mac (
	input  wire               clk,
	input  wire [11:0]        a,
	input  wire signed [17:0] k,
	input  wire signed [33:0] c,
	output reg  signed [33:0] p
);
	reg signed [12:0] ar;
	reg signed [17:0] kr;
	reg signed [30:0] m;
	always @(posedge clk) begin
		ar <= {1'b0, a};
		kr <= k;
		m  <= ar * kr;
		p  <= m + c;
	end
endmodule

module fe_csc #(
	parameter integer BUG = 0          // bench self-test (sim/fe/run.py --bugs)
) (
	input  wire        clk,
	input  wire [3:0]  sel_req,      // coefficient set wanted
	input  wire        hold,         // a frame is being captured
	output reg  [3:0]  sel = 4'd15,  // set loaded (15: none yet)
	output wire        ready,        // ... completely
	input  wire        is422,
	input  wire        i_v,
	input  wire [23:0] i_d,          // {ch2, ch1, ch0}
	input  wire        i_sof, i_eol, i_lastrow, i_abort,
	output wire        o_v,
	output reg  [7:0]  o_y, o_cb, o_cr,
	output wire        o_sof, o_eol, o_lastrow, o_abort
);
	localparam integer ML = 6;       // matrix latency

	// ---------------- unpack
	reg        v1 = 1'b0, v2 = 1'b0, v3 = 1'b0, e1, e2, e3, par1, par2, par3, xpar = 1'b0;
	reg [23:0] d1, d2, d3;
	reg [3:0]  f1 = 4'd0, f2 = 4'd0, f3 = 4'd0;      // {abort, lastrow, eol, sof}
	reg [11:0] cb_k, cr_k = 12'h800;
	wire        par_i = i_sof ? 1'b0 : xpar;         // column parity of the incoming pixel
	wire [11:0] c1 = {d1[23:16], d1[7:4]};
	wire [11:0] c2 = {d2[23:16], d2[7:4]};
	wire [11:0] c3 = {d3[23:16], d3[7:4]};
	wire        nx1 = v2 && !e3;                     // stage 2 holds the next pixel of this line
	wire        nx2 = nx1 && v1 && !e2;              // stage 1 holds the one after
	wire [11:0] cb_n = nx1 ? c2 : cb_k;
	wire [11:0] cr_n = nx2 ? c1 : cr_k;
	wire [12:0] cb_m = {1'b0, cb_k} + {1'b0, cb_n} + 13'd1;
	wire [12:0] cr_m = {1'b0, cr_k} + {1'b0, cr_n} + 13'd1;
	wire [11:0] cr_e = nx1 ? c2 : cr_k;              // even pixel: its Cr is on the next pixel
	reg        uv = 1'b0;
	reg [11:0] u0, u1, u2;
	reg [3:0]  uf = 4'd0;
	always @(posedge clk) begin
		v1 <= i_v; d1 <= i_d; e1 <= i_v && i_eol; par1 <= par_i;
		f1 <= {i_abort, i_lastrow, i_eol, i_sof};
		if (i_v) xpar <= i_eol ? 1'b0 : ~par_i;
		v2 <= v1; d2 <= d1; e2 <= e1; par2 <= par1; f2 <= f1;
		v3 <= v2; d3 <= d2; e3 <= e2; par3 <= par2; f3 <= f2;
		uv <= v3; uf <= f3;
		if (!is422) begin
			u0 <= {d3[23:16], 4'd0};
			u1 <= {d3[15:8], 4'd0};
			u2 <= {d3[7:0], 4'd0};
		end else begin
			u1 <= {d3[15:8], d3[3:0]};
			if (!par3) begin
				u2 <= c3;
				u0 <= cr_e;
			end else begin
				u2 <= BUG == 2 ? cb_k : cb_m[12:1];
				u0 <= BUG == 2 ? cr_k : cr_m[12:1];
			end
		end
		if (v3) begin
			if (!par3) begin
				cb_k <= c3;
				cr_k <= cr_e;
			end
			if (e3)
				cr_k <= 12'h800;
		end
		if (f3[3])                                   // abort: the line may end without eol
			cr_k <= 12'h800;
	end

	// ---------------- matrix
	(* rom_style = "block" *) reg [31:0] rom [0:255];
	initial begin
		`include "fe_csc_coef.vh"
	end
	reg  [161:0] k = 162'd0;
	reg  [95:0]  o = 96'd0;
	reg  [31:0]  rq;
	reg  [3:0]   ld_n = 4'd0;        // word being read
	reg          ld = 1'b0, ld_q = 1'b0;
	// the previous clock's word goes to o (words 0..2) or k: the two strobes registered from
	// ld / ld_n (= ld_q && ld_nq < 3 and ld_q && ld_nq >= 3), so that the 96 + 162 enables
	// do not wait for a compare (timing, cp19 P0). BUG 21: the two swapped.
	reg          ld_o = 1'b0, ld_k = 1'b0;
	reg  [4:0]   quiet = 5'd0;       // clocks since hold was high (saturating at 16)
	assign ready = !ld && !ld_q;
	always @(posedge clk) begin
		quiet <= hold ? 5'd0 : quiet[4] ? quiet : quiet + 5'd1;
		rq    <= rom[{sel, ld_n}];
		ld_q  <= ld;
		ld_o  <= ld && (BUG == 21 ? ld_n >= 4'd3 : ld_n < 4'd3);
		ld_k  <= ld && (BUG == 21 ? ld_n < 4'd3 : ld_n >= 4'd3);
		if (ld) begin
			ld_n <= ld_n + 4'd1;
			if (ld_n == 4'd11)
				ld <= 1'b0;
		end else if (!ld_q && !hold && quiet[4] && sel != sel_req) begin
			sel  <= sel_req;
			ld   <= 1'b1;
			ld_n <= 4'd0;
		end
		if (ld_o)                        // the word read in the previous clock
			o <= {rq, o[95:32]};
		if (ld_k)
			k <= {rq[17:0], k[161:18]};
	end
	reg  [11:0]  u1d, u2d, u2dd;
	always @(posedge clk) begin
		u1d  <= u1;
		u2d  <= u2;
		u2dd <= u2d;
	end
	wire signed [33:0] pa [0:2];
	wire signed [33:0] pb [0:2];
	wire signed [33:0] pc [0:2];
	genvar j;
	generate for (j = 0; j < 3; j = j + 1) begin : row
		fe_mac m0 (.clk(clk), .a(u0),   .k(k[54*j +: 18]),      .c({{2{o[32*j + 31]}}, o[32*j +: 32]}), .p(pa[j]));
		fe_mac m1 (.clk(clk), .a(BUG == 3 ? u1 : u1d),  .k(k[54*j + 18 +: 18]), .c(pa[j]), .p(pb[j]));
		fe_mac m2 (.clk(clk), .a(u2dd), .k(k[54*j + 36 +: 18]), .c(pb[j]), .p(pc[j]));
	end endgenerate
	function [7:0] clamp(input [33:0] v);
		clamp = v[33] ? 8'd0 : (|v[32:28] && BUG != 1) ? 8'd255 : v[27:20];
	endfunction
	reg [ML-1:0]   dv = 0;
	reg [4*ML-1:0] df = 0;
	always @(posedge clk) begin
		o_y  <= clamp(pc[0]);
		o_cb <= clamp(pc[1]);
		o_cr <= clamp(pc[2]);
		dv   <= {dv[ML-2:0], uv};
		df   <= {df[4*ML-5:0], uf};
	end
	assign o_v = dv[ML-1];
	assign {o_abort, o_lastrow, o_eol, o_sof} = df[4*ML-1 -: 4];
endmodule
`default_nettype wire
