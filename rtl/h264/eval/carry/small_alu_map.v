// Map small $alu cells to plain logic (LUTs after abc9) instead of a CARRY4 chain.
//
//   techmap -D SMALL_ALU_MAX=<w> [-D SMALL_ALU_CONST_ONLY] -map small_alu_map.v t:$alu
//
// Run between synth_xilinx's `coarse`/`map_ffram` and `fine` steps (synth_variant.sh): an $alu
// this rule leaves alone (_TECHMAP_FAIL_) goes on to xilinx/arith_map.v and its CARRY4s as before.
// Taken: Y_WIDTH <= SMALL_ALU_MAX and, with SMALL_ALU_CONST_ONLY, one operand all constant
// (counters, x + k, compares against a constant that cmp2lut did not already take).
// The logic is the ripple-carry definition of $alu (yosys techmap.v's _90_alu with a ripple
// $lcu): X = A ^ B', CO[i] = G[i] | P[i] & CO[i-1], Y = X ^ {CO, CI}; abc9 then maps it.
(* techmap_celltype = "$alu" *)
module _carry_small_alu (A, B, CI, BI, X, Y, CO);
	parameter A_SIGNED = 0;
	parameter B_SIGNED = 0;
	parameter A_WIDTH = 1;
	parameter B_WIDTH = 1;
	parameter Y_WIDTH = 1;
	parameter _TECHMAP_CONSTMSK_A_ = 0;
	parameter _TECHMAP_CONSTMSK_B_ = 0;

	(* force_downto *) input [A_WIDTH-1:0] A;
	(* force_downto *) input [B_WIDTH-1:0] B;
	input CI, BI;
	(* force_downto *) output [Y_WIDTH-1:0] X, Y, CO;

`ifndef SMALL_ALU_MAX
`define SMALL_ALU_MAX 4
`endif
	localparam A_CONST = _TECHMAP_CONSTMSK_A_ == {A_WIDTH{1'b1}};
	localparam B_CONST = _TECHMAP_CONSTMSK_B_ == {B_WIDTH{1'b1}};
`ifdef SMALL_ALU_CONST_ONLY
	localparam TAKE = Y_WIDTH <= `SMALL_ALU_MAX && (A_CONST || B_CONST);
`else
	localparam TAKE = Y_WIDTH <= `SMALL_ALU_MAX;
`endif
	wire _TECHMAP_FAIL_ = !TAKE;

	(* force_downto *) wire [Y_WIDTH-1:0] A_buf, B_buf;
	\$pos #(.A_SIGNED(A_SIGNED), .A_WIDTH(A_WIDTH), .Y_WIDTH(Y_WIDTH)) A_conv (.A(A), .Y(A_buf));
	\$pos #(.A_SIGNED(B_SIGNED), .A_WIDTH(B_WIDTH), .Y_WIDTH(Y_WIDTH)) B_conv (.A(B), .Y(B_buf));

	(* force_downto *) wire [Y_WIDTH-1:0] AA = A_buf;
	(* force_downto *) wire [Y_WIDTH-1:0] BB = BI ? ~B_buf : B_buf;
	(* force_downto *) wire [Y_WIDTH-1:0] P = AA ^ BB;
	(* force_downto *) wire [Y_WIDTH-1:0] G = AA & BB;
	(* force_downto *) wire [Y_WIDTH:0] C;
	assign C[0] = CI;
	genvar i;
	generate
		for (i = 0; i < Y_WIDTH; i = i + 1) begin : rip
			assign C[i+1] = G[i] | (P[i] & C[i]);
		end
	endgenerate
	assign X = P;
	assign CO = C[Y_WIDTH:1];
	assign Y = P ^ C[Y_WIDTH-1:0];
endmodule
