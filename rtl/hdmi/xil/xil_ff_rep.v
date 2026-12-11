// N copies of one registered signal (for a high-fanout enable: each copy
// drives one group of loads, and the placer puts it near them). FDRE
// primitives, because Yosys merges identical inferred flops (keep does not
// stop opt_merge).
module xil_ff_rep #(
	parameter integer N = 8
) (
	input  wire         clk,
	input  wire         d,
	output wire [N-1:0] q
);
	genvar i;
	generate for (i = 0; i < N; i = i + 1) begin : r
		FDRE #(.INIT(1'b0)) f (.C(clk), .CE(1'b1), .R(1'b0), .D(d), .Q(q[i]));
	end endgenerate
endmodule
