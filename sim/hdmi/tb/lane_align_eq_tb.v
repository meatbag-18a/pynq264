// Clock-by-clock equivalence of rx_lane_align (eye map in LUT-RAM) against
// rx_lane_align_ref (the previous flop-array version), sim/hdmi/lane_align_eq.sh.
// Both see the same symbol stream; each gets it through its own IDELAY tap: taps outside
// [LO, HI] flip one random bit per word (the eye), the stream sits at bit offset OFS.
// Every output of both is compared every clock (!==, so X differences count too).
// Events: reset during the first scan, lock, `rescan`, a bit slip (OFS + 3: the lock
// monitor sees invalid symbols and starts a scan by itself), relock, a narrower eye.
// Short window (WIN_LOG2 8, MIN_TOK 4) so a scan takes ~9.4k clocks.
// +seed=N picks the eye, the offset and the data (+cycles=N, default 160000: all events).
// Prints PASS/FAIL and the end state.
`timescale 1ns/1ps
module lane_align_eq_tb;
	reg clk = 0; always #1 clk = ~clk;
	reg rst = 1, rescan = 0;
	integer seed, seed0;
	wire [9:0] wa, wb; wire lda, ldb, ca, cb, ia, ib, la, lb;
	wire [4:0] ta, tb, esa, esb, ela, elb; wire [3:0] oa, ob; wire [7:0] sa, sb;
	reg [9:0] rawa, rawb;
	reg [19:0] str;
	reg [9:0] cur, prev;
	integer cyc, k, mism, locks;
	reg [4:0] LO, HI;
	reg [3:0] OFS;
	reg la_d;
	integer N;
	rx_lane_align_ref #(.WIN_LOG2(8), .MIN_TOK(4)) A (.clk(clk), .rst(rst), .rescan(rescan), .raw(rawa),
		.dly_ld(lda), .dly_tap(ta), .word(wa), .word_ctrl(ca), .word_invalid(ia), .locked(la), .eye_start(esa),
		.eye_len(ela), .offset(oa), .scans(sa));
	rx_lane_align #(.WIN_LOG2(8), .MIN_TOK(4)) B (.clk(clk), .rst(rst), .rescan(rescan), .raw(rawb),
		.dly_ld(ldb), .dly_tap(tb), .word(wb), .word_ctrl(cb), .word_invalid(ib), .locked(lb), .eye_start(esb),
		.eye_len(elb), .offset(ob), .scans(sb));
	// control tokens (4 of 6) and two video-like words
	function [9:0] mk; input integer r; begin
		case (r % 6) 0: mk = 10'b1101010100; 1: mk = 10'b0010101011; 2: mk = 10'b0101010100;
		3: mk = 10'b1010101011; 4: mk = 10'b0111110000; default: mk = 10'b1000001111; endcase end endfunction
	function [9:0] noisy; input [9:0] w; input [4:0] t; input integer r; begin
		noisy = (t >= LO && t <= HI) ? w : w ^ (10'd1 << (r % 10)); end endfunction
	initial begin
		if (!$value$plusargs("seed=%d", seed)) seed = 1;
		if (!$value$plusargs("cycles=%d", N)) N = 160000;
		seed0 = seed;
		seed = seed * 7919 + 104729;
		k = $random(seed); k = $random(seed);
		LO = 3 + ({$random(seed)} % 16); HI = LO + 3 + ({$random(seed)} % 8); OFS = {$random(seed)} % 10;
		$display("seed %0d: eye %0d..%0d, OFS %0d", seed0, LO, HI, OFS);
		$fflush;
		mism = 0; locks = 0; prev = 0; la_d = 0;
		repeat (5) @(posedge clk);
		rst = 0;
		for (cyc = 0; cyc < N; cyc = cyc + 1) begin
			@(negedge clk);
			cur = mk($random(seed) & 255);
			str = {cur, prev};
			k = $random(seed);
			rawa = noisy(str[OFS +: 10], ta, k);
			rawb = noisy(str[OFS +: 10], tb, k);
			prev = cur;
			rst    = (cyc >= 4000 && cyc < 4010);          // during the first scan
			rescan = (cyc == 50000);
			if (cyc == 80000) OFS = (OFS + 3) % 10;      // bit slip: the monitor rescans
			if (cyc == 120000) HI = LO + 2;              // narrower eye for the next scan
			if (cyc == 120001) rescan = 1;
			if ({wa, lda, ca, ia, la, ta, esa, ela, oa, sa} !== {wb, ldb, cb, ib, lb, tb, esb, elb, ob, sb}) begin
				if (mism < 5) $display("MISMATCH cyc %0d: ref %b new %b", cyc,
					{wa, lda, ca, ia, la, ta, esa, ela, oa, sa}, {wb, ldb, cb, ib, lb, tb, esb, elb, ob, sb});
				mism = mism + 1;
			end
			if (la && !la_d) locks = locks + 1;
			la_d = la;
		end
		$display("%s seed %0d eye %0d..%0d OFS %0d: locks %0d, end locked %b off %0d eye %0d+%0d scans %0d, mismatches %0d",
			(mism == 0 && locks >= 4) ? "PASS" : "FAIL", seed0, LO, HI, OFS, locks, la, oa, esa, ela, sa, mism);
		$finish;
	end
endmodule
