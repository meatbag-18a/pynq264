// Measures the incoming raster from the decoded tap: total and active
// pixels per line, total and active lines per frame, sync polarities and
// interlace (vsync starting at a different pixel in alternate fields).
// Values update once per frame.
module rx_mode_detect (
	input  wire        clk,
	input  wire        de,
	input  wire        hsync,
	input  wire        vsync,
	output reg  [12:0] h_total,
	output reg  [12:0] h_active,
	output reg  [11:0] v_total,
	output reg  [11:0] v_active,
	output reg         h_pol,       // 1 = sync pulse high (level outside DE is low)
	output reg         v_pol,
	output reg         interlaced,
	output reg  [15:0] frames       // frame counter (wraps)
);
	// inputs registered first (timing: the decoder's tap signals cross a large part of the
	// die to get here); every measurement is delayed by the same clock, so the values are
	// unchanged
	reg de_i = 1'b0, hs_i = 1'b0, vs_i = 1'b0;
	always @(posedge clk) begin
		de_i <= de;
		hs_i <= hsync;
		vs_i <= vsync;
	end
	reg hs_d, vs_d, de_d;
	reg [12:0] hcnt, hact, hact_line;
	reg [11:0] vcnt, vact;
	reg [12:0] vs_pos, vs_pos_prev;
	reg        line_had_de;
	// polarity: the level of the sync signal during active video is its
	// inactive level
	wire hs_act = hs_i ^ ~h_pol;
	wire vs_act = vs_i ^ ~v_pol;
	reg  hsa_d, vsa_d;
	initial begin
		h_pol = 1; v_pol = 1; frames = 0;
	end
	always @(posedge clk) begin
		de_d <= de_i;
		if (de_i) begin
			h_pol <= ~hs_i;
			v_pol <= ~vs_i;
		end
		hsa_d <= hs_act;
		vsa_d <= vs_act;
		hcnt  <= hcnt + 13'd1;
		if (de_i)
			hact <= hact + 13'd1;
		if (hs_act && !hsa_d) begin        // leading edge of hsync = new line
			h_total <= hcnt + 13'd1;
			hcnt    <= 0;
			if (hact != 0)
				hact_line <= hact;
			hact    <= 0;
			vcnt    <= vcnt + 12'd1;
			if (hact != 0)
				vact <= vact + 12'd1;
		end
		if (vs_act && !vsa_d) begin        // leading edge of vsync = new frame
			// (in progressive formats it coincides with an hsync edge,
			// whose line still belongs to the frame that ends here)
			v_total     <= vcnt + (hs_act && !hsa_d);
			v_active    <= vact + (hs_act && !hsa_d && hact != 0);
			h_active    <= hact_line;
			vcnt        <= 0;
			vact        <= 0;
			vs_pos_prev <= vs_pos;
			vs_pos      <= hcnt;
			interlaced  <= (hcnt > vs_pos + 13'd16) || (vs_pos > hcnt + 13'd16);
			frames      <= frames + 16'd1;
		end
	end
endmodule
