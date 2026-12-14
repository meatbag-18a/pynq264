// Mode A video front end (pixel clock): column padding and 4:2:0.
//
// Padding: after the last pixel of a line the pixel is repeated until the line length is
// a multiple of 16 (i_eol moves to the last repeated pixel). This uses up to 15 clocks of
// the horizontal blanking; a pixel arriving meanwhile raises the abort marker.
// (Row padding is done by the writer, which repeats the last row's bursts.)
//
// 4:2:0: Cb / Cr = (a + b + c + d + 2) >> 2 over each 2 x 2 block (chroma sited in the
// centre of the block). The horizontal sums of the even rows wait in a 1024 x 18 line
// buffer (block RAM). If the last row is an even row (odd picture height), its chroma is
// (a + b + 1) >> 1, i.e. the row paired with its own copy.
//
// Luma: y_* one clock after the (padded) pixel; chroma (three clocks after the second
// pixel of a pair): c_v with c_cb / c_cr once per two
// pixels on odd rows (and on an even last row), c_eol on the last sample of the row,
// c_lastrow on the last chroma row. o_abort: in stream order with the luma.
`default_nettype none
module fe_ds #(
	parameter integer BUG = 0          // bench self-test (sim/fe/run.py --bugs)
) (
	input  wire       clk,
	input  wire       rst,
	input  wire       i_v,
	input  wire [7:0] i_y, i_cb, i_cr,
	input  wire       i_sof, i_eol, i_lastrow, i_abort,
	output reg        y_v = 1'b0,
	output reg  [7:0] y,
	output reg        y_sof = 1'b0,
	output reg        y_eol = 1'b0,
	output reg        y_lastrow = 1'b0,
	output reg        c_v = 1'b0,
	output reg  [7:0] c_cb, c_cr,
	output reg        c_eol = 1'b0,
	output reg        c_lastrow = 1'b0,
	output reg        o_abort = 1'b0
);
	// ---------------- column padding
	reg       padding = 1'b0, newline = 1'b1;
	reg [3:0] xc = 4'd0;
	reg [7:0] p_cb, p_cr;
	wire [3:0] nx = (i_sof || newline) ? 4'd0 : xc + 4'd1;
	always @(posedge clk) begin
		y_v     <= 1'b0;
		y_sof   <= 1'b0;
		y_eol   <= 1'b0;
		o_abort <= i_abort;
		if (rst || i_abort) begin
			padding <= 1'b0;
			newline <= 1'b1;
		end else if (i_v) begin
			y_v <= 1'b1;
			y <= i_y; p_cb <= i_cb; p_cr <= i_cr;
			y_sof     <= i_sof;
			y_lastrow <= i_lastrow;
			xc        <= nx;
			newline   <= 1'b0;
			if (padding) begin                 // blanking shorter than the padding
				o_abort <= 1'b1;
				padding <= 1'b0;
				newline <= 1'b1;
			end else if (i_eol) begin
				if (nx == 4'd15) begin
					y_eol   <= 1'b1;
					newline <= 1'b1;
				end else
					padding <= 1'b1;
			end
		end else if (padding) begin
			y_v <= 1'b1;
			xc  <= xc + 4'd1;
			if (xc == 4'd14) begin
				y_eol   <= 1'b1;
				padding <= 1'b0;
				newline <= 1'b1;
			end
		end
	end

	// ---------------- 4:2:0
	reg [17:0] lb [0:1023];
	reg [17:0] lbq;
	reg [9:0]  cx = 10'd0, q_cx;
	reg        rpar = 1'b0, q_v = 1'b0, q_rpar, q_last, q_eol;
	reg [7:0]  e_cb, e_cr;
	reg [8:0]  hs_cb, hs_cr;
	wire [9:0] cx_c   = y_sof ? 10'd0 : cx;
	wire       rpar_c = y_sof ? 1'b0 : rpar;
	wire [10:0] rnd = BUG == 4 ? 11'd1 : 11'd2;
	// The line buffer's read data is registered once more (lbq2) before the sums, and
	// everything that travels with it (r_*) one clock later too (timing: the BRAM
	// clock-to-out plus the adders was a clk_px limiter). BUG 23: the side signals are
	// not delayed (taken from the q_* stage).
	reg [17:0] lbq2;
	reg        r_v_q = 1'b0, r_rpar_q, r_last_q, r_eol_q;
	reg [9:0]  r_cx_q;
	reg [8:0]  r_cb_q, r_cr_q;
	wire       r_v    = BUG == 23 ? q_v    : r_v_q;
	wire       r_rpar = BUG == 23 ? q_rpar : r_rpar_q;
	wire       r_last = BUG == 23 ? q_last : r_last_q;
	wire       r_eol  = BUG == 23 ? q_eol  : r_eol_q;
	wire [9:0] r_cx   = BUG == 23 ? q_cx   : r_cx_q;
	wire [8:0] r_cb   = BUG == 23 ? hs_cb  : r_cb_q;
	wire [8:0] r_cr   = BUG == 23 ? hs_cr  : r_cr_q;
	wire [10:0] s_cb = {2'd0, r_cb} + (r_rpar ? {2'd0, lbq2[8:0]} + rnd : {2'd0, r_cb} + rnd);
	wire [10:0] s_cr = {2'd0, r_cr} + (r_rpar ? {2'd0, lbq2[17:9]} + rnd : {2'd0, r_cr} + rnd);
	always @(posedge clk) begin
		if (y_v && xc[0])
			lbq <= lb[cx_c];
		if (r_v && !r_rpar)
			lb[r_cx] <= {r_cr, r_cb};
	end
	always @(posedge clk) begin
		lbq2     <= lbq;
		r_v_q    <= q_v;
		r_rpar_q <= q_rpar;
		r_last_q <= q_last;
		r_eol_q  <= q_eol;
		r_cx_q   <= q_cx;
		r_cb_q   <= hs_cb;
		r_cr_q   <= hs_cr;
	end
	always @(posedge clk) begin
		q_v <= 1'b0;
		c_v <= 1'b0;
		if (y_v) begin
			if (y_sof) begin
				cx   <= 10'd0;
				rpar <= 1'b0;
			end
			if (!xc[0]) begin
				e_cb <= p_cb;
				e_cr <= p_cr;
			end else begin
				hs_cb  <= {1'b0, e_cb} + {1'b0, p_cb};
				hs_cr  <= {1'b0, e_cr} + {1'b0, p_cr};
				q_v    <= 1'b1;
				q_cx   <= cx_c;
				q_rpar <= rpar_c;
				q_last <= y_lastrow;
				q_eol  <= y_eol;
				cx     <= y_eol ? 10'd0 : cx_c + 10'd1;
				if (y_eol)
					rpar <= ~rpar_c;
			end
		end
		if (r_v && (r_rpar || (r_last && BUG != 5))) begin
			c_v       <= 1'b1;
			c_cb      <= s_cb[9:2];
			c_cr      <= s_cr[9:2];
			c_eol     <= r_eol;
			c_lastrow <= r_last;
		end
	end
endmodule
`default_nettype wire
