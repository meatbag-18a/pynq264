// Combinational classification and decode of one received 10-bit symbol.
// `invalid` is set when the word is neither a control token, a TERC4
// code, a guard band nor a TMDS video code that some disparity state could
// produce. Used by the lane aligner (on every candidate bit offset) and by
// the decoder.
module tmds_classify (
	input  wire [9:0] s,
	output wire       is_ctrl,
	output wire [1:0] ctrl,
	output wire       is_terc,
	output wire [3:0] terc,
	output wire       is_vid,     // valid video symbol (any disparity state)
	output wire [7:0] d,          // decoded video byte
	output wire       invalid
);
	`include "tmds_fn.vh"
	`include "tmds_tables.vh"

	assign is_ctrl = (s == 10'b1101010100) || (s == 10'b0010101011) ||
	                 (s == 10'b0101010100) || (s == 10'b1010101011);
	assign ctrl    = (s == 10'b1101010100) ? 2'b00 :
	                 (s == 10'b0010101011) ? 2'b01 :
	                 (s == 10'b0101010100) ? 2'b10 : 2'b11;

	reg       t_hit;
	reg [3:0] t_val;
	integer k;
	always @(*) begin
		t_hit = 1'b0;
		t_val = 4'd0;
		for (k = 0; k < 16; k = k + 1)
			if (s == terc4(k)) begin
				t_hit = 1'b1;
				t_val = k;
			end
	end
	assign is_terc = t_hit;
	assign terc    = t_val;

	wire [7:0] qm = s[9] ? ~s[7:0] : s[7:0];
	assign d[0] = qm[0];
	genvar i;
	generate for (i = 1; i < 8; i = i + 1) begin : dec
		assign d[i] = s[8] ? (qm[i] ^ qm[i-1]) : ~(qm[i] ^ qm[i-1]);
	end endgenerate
	assign is_vid  = TMDS_VIDEO_OK[s];
	assign invalid = ~TMDS_LEGAL[s];
endmodule
