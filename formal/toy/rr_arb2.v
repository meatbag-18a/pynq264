// Two-requester round-robin arbiter: the toy design that proves the
// SymbiYosys flow (formal/toy/toy.sby) works end to end.
//
// gnt is combinational from req; `last` remembers who was granted last, and
// on contention the other requester wins.
//
// `define BROKEN gives requester 0 fixed priority, which starves requester 1;
// the fairness assertion below must catch it (task prove_broken).
`default_nettype none

module rr_arb2 (
	input  wire       clk,
	input  wire       rst,
	input  wire [1:0] req,
	output wire [1:0] gnt
);
	reg last;	// 1: requester 1 had the last grant

`ifdef BROKEN
	wire prefer1 = 1'b0;
`else
	wire prefer1 = ~last;
`endif

	assign gnt = (req == 2'b11) ? (prefer1 ? 2'b10 : 2'b01) : req;

	always @(posedge clk)
		if (rst)
			last <= 1'b0;
		else if (|gnt)
			last <= gnt[1];

`ifdef FORMAL
	reg f_past_valid = 1'b0;
	always @(posedge clk)
		f_past_valid <= 1'b1;

	// Start in reset.
	always @(*)
		if (!f_past_valid)
			assume (rst);

	always @(*) begin
		// Only requesters get grants, at most one at a time.
		assert ((gnt & ~req) == 2'b00);
		assert ($onehot0(gnt));
		// Work conserving: someone asks, someone gets it.
		if (|req)
			assert (|gnt);
	end

	// Fairness: a requester refused in one cycle that still asks in the
	// next is granted then (no starvation under contention).
	always @(posedge clk)
		if (f_past_valid && !$past(rst)) begin
			if ($past(req[0] && !gnt[0]) && req[0])
				assert (gnt[0]);
			if ($past(req[1] && !gnt[1]) && req[1])
				assert (gnt[1]);
		end

	// Reachability: alternation under constant contention.
	always @(posedge clk)
		if (f_past_valid && !$past(rst))
			cover ($past(req == 2'b11 && gnt == 2'b01)
			       && req == 2'b11 && gnt == 2'b10);
`endif
endmodule
