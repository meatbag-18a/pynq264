// T2 hardware check: carry chains built by nextpnr's packer, checked against
// gate-level references, on the PYNQ-Z1 LEDs.
//
// The `+`/`-`/`<` operators below become CARRY4 chains (synth_xilinx maps
// $alu to CARRY4). The references are written as explicit ripple gates, which
// yosys keeps as LUT logic: no CARRY4 on the reference side. Each unit drives
// the carry DI inputs from a different kind of source, the cases T2 changes:
//   cnt   incrementers, + 3        DI from the counter's own FFs
//   ext   a[15:0] + b              DI constant 0 above bit 15 (yosys sets
//                                  DI = A; the bypass carries GND)
//   add   a + b, operands in FFs   DI from a flip-flop
//   addc  a + b + cin              CYINIT from a net, so DI[0] of the root
//                                  must stay on a LUT (the CYINIT owns AX)
//   sub   a - b                    DI from a flip-flop, CYINIT constant 1
//   tree  (a + b) + (c + d)        DI from another CARRY4's O outputs
//   shx   (a ^ c) + b, a ^ c also  DI from a LUT with other loads
//         an output
//   acc   acc + a                  DI from the accumulator's own FFs
//   lt    a < b                    carry-out only (comparator)
//   l6    f6(...) + b              S driven by a 6-input LUT
//   nar   six 5-bit a + b          positions 5-7 of each CARRY4 unread: with
//                                  -o carry-trim=on their S/DI are dropped and
//                                  their LUTs are free for other logic
// Operands come from a 128-bit XNOR LFSR (all-zero is a legal state).
// Everything steps on a 1-in-16 clock enable, so the deep gate-level
// references and the carry chains have 16 clock periods (128 ns) to settle,
// and the compare 8; nextpnr's timing report does not know these multicycle
// paths and reports a lower Fmax than the 125 MHz clock (run.sh passes
// --timing-allow-fail).
//
// LEDs: LD0 heartbeat (~1 Hz); LD1 on = no mismatch since the last clear;
// LD2 on = a mismatch was seen (sticky); LD3 parity of the shx operand
// register (half-lit: shows the stimulus is running).
// BTN0 corrupts the reference while held (LD2 must come on: proves the
// checker can fail). BTN1 clears LD2.
module carry_test_top (
	input  wire       clk,
	input  wire [1:0] btn,
	output wire [3:0] led
);
	localparam W = 32;

	// ---------------------------------------------------------------- pacing
	reg [3:0] div;
	reg       ce;
	always @(posedge clk) begin
		div <= div + 4'd1;
		ce  <= div == 4'd15;
	end

	reg [1:0] btn_s0, btn_s1;
	always @(posedge clk) begin
		btn_s0 <= btn;
		btn_s1 <= btn_s0;
	end
	wire inject = btn_s1[0];
	wire clear  = btn_s1[1];

	// ---------------------------------------------------------------- stimulus
	reg [127:0] lfsr;
	always @(posedge clk)
		if (ce)
			lfsr <= {lfsr[126:0], ~(lfsr[127] ^ lfsr[125] ^ lfsr[100] ^ lfsr[98])};

	reg [W-1:0] a, b, c, d;
	reg         cin;
	reg [5:0]   f;
	always @(posedge clk)
		if (ce) begin
			a   <= lfsr[31:0];
			b   <= lfsr[63:32];
			c   <= lfsr[95:64];
			d   <= lfsr[127:96];
			cin <= lfsr[17] ^ lfsr[93];
			f   <= lfsr[69:64] ^ lfsr[5:0];
		end
	// The references read their own copies of the operands, stored inverted so
	// that no yosys pass can merge them with the registers above: with shared
	// operands abc9, which sees through the CARRY4 whitebox, computes part of
	// a reference with the carry chain it should check (check_ref_cones.py).
	// The init values make the references start from the same all-zero
	// operands as the DUT (flip-flops come up 0), which the accumulators need.
	reg [W-1:0] na = {W{1'b1}}, nb = {W{1'b1}}, nc = {W{1'b1}}, nd = {W{1'b1}};
	reg         ncin = 1'b1;
	reg [5:0]   nf = 6'h3f;
	always @(posedge clk)
		if (ce) begin
			na   <= ~lfsr[31:0];
			nb   <= ~lfsr[63:32];
			nc   <= ~lfsr[95:64];
			nd   <= ~lfsr[127:96];
			ncin <= ~(lfsr[17] ^ lfsr[93]);
			nf   <= ~(lfsr[69:64] ^ lfsr[5:0]);
		end
	wire [W-1:0] ra = ~na, rb = ~nb, rc = ~nc, rd = ~nd;
	wire         rcin = ~ncin;
	wire [5:0]   rf = ~nf;

	// ---------------------------------------------------------------- references
	function [W-1:0] radd(input [W-1:0] x, input [W-1:0] y, input ci);
		integer i;
		reg k;
		begin
			k = ci;
			for (i = 0; i < W; i = i + 1) begin
				radd[i] = x[i] ^ y[i] ^ k;
				k = (x[i] & y[i]) | (k & (x[i] ^ y[i]));
			end
		end
	endfunction
	function rlt(input [W-1:0] x, input [W-1:0] y);	// x < y, unsigned
		integer i;
		begin
			rlt = 1'b0;
			for (i = 0; i < W; i = i + 1)
				rlt = (~x[i] & y[i]) | (~(x[i] ^ y[i]) & rlt);
		end
	endfunction

	// ---------------------------------------------------------------- units
	// a 6-input function for the l6 unit (one LUT6 per bit after abc9)
	wire [W-1:0] g6, rg6;
	genvar gi;
	generate
		for (gi = 0; gi < W; gi = gi + 1) begin : g_f6
			assign g6[gi]  = ^{f[gi % 6] & a[gi], f[(gi + 1) % 6] | c[gi], f[(gi + 2) % 6], d[gi]};
			assign rg6[gi] = ^{rf[gi % 6] & ra[gi], rf[(gi + 1) % 6] | rc[gi], rf[(gi + 2) % 6], rd[gi]};
		end
	endgenerate

	// four counters
	reg [W-1:0] cnt0, cnt1, cnt2, cnt3, rcnt0, rcnt1, rcnt2, rcnt3;
	reg [W-1:0] ext_q, rext_q;
	reg [W-1:0] add_q, addc_q, sub_q, tree_q, shx_q, shx_x, acc_q, l6_q;
	reg [W-1:0] radd_q, raddc_q, rsub_q, rtree_q, rshx_q, racc_q, rl6_q;
	reg         lt_q, rlt_q;
	reg [29:0]  nar_q, rnar_q;
	wire [29:0] rnar;
	generate
		for (gi = 0; gi < 6; gi = gi + 1) begin : g_nar
			wire [W-1:0] r = radd({{(W - 5){1'b0}}, ra[5*gi +: 5]}, {{(W - 5){1'b0}}, rc[5*gi +: 5]}, 1'b0);
			assign rnar[5*gi +: 5] = r[4:0];
		end
	endgenerate
	wire [W-1:0] x_ac = a ^ c;
	wire [W-1:0] rx_ac = ra ^ rc;
	always @(posedge clk)
		if (ce) begin
			cnt0 <= cnt0 + 1'b1;
			cnt1 <= cnt1 + 1'b1;
			cnt2 <= cnt2 + {W{1'b0}} + 2'd3;
			cnt3 <= cnt3 + 1'b1;
			rcnt0 <= radd(rcnt0, {W{1'b0}}, 1'b1);
			rcnt1 <= radd(rcnt1, {W{1'b0}}, 1'b1);
			rcnt2 <= radd(rcnt2, 3, 1'b0);
			rcnt3 <= radd(rcnt3, {W{1'b0}}, 1'b1);

			ext_q  <= a[15:0] + b;
			add_q  <= a + b;
			addc_q <= a + b + cin;
			sub_q  <= a - b;
			tree_q <= (a + b) + (c + d);
			shx_x  <= x_ac;
			shx_q  <= x_ac + b;
			acc_q  <= acc_q + a;
			lt_q   <= a < b;
			l6_q   <= g6 + b;
			nar_q  <= {a[29:25] + c[29:25], a[24:20] + c[24:20], a[19:15] + c[19:15],
			           a[14:10] + c[14:10], a[9:5] + c[9:5], a[4:0] + c[4:0]};

			rext_q  <= radd({{(W - 16){1'b0}}, ra[15:0]}, rb, 1'b0);
			radd_q  <= radd(ra, rb, 1'b0) ^ {{(W - 1){1'b0}}, inject};
			raddc_q <= radd(ra, rb, rcin);
			rsub_q  <= radd(ra, ~rb, 1'b1);
			rtree_q <= radd(radd(ra, rb, 1'b0), radd(rc, rd, 1'b0), 1'b0);
			rshx_q  <= radd(rx_ac, rb, 1'b0);
			racc_q  <= radd(racc_q, ra, 1'b0);
			rlt_q   <= rlt(ra, rb);
			rl6_q   <= radd(rg6, rb, 1'b0);
			rnar_q  <= rnar;
		end

	// ---------------------------------------------------------------- check
	// The result registers load on ce (div == 0 after it). Compare half way to
	// the next load, so the compare logic also has 8 clock periods.
	wire check = div == 4'd8;
	wire mismatch = (cnt0 != rcnt0) | (cnt1 != rcnt1) | (cnt2 != rcnt2) | (cnt3 != rcnt3) |
	                (ext_q != rext_q) | (add_q != radd_q) | (addc_q != raddc_q) | (sub_q != rsub_q) |
	                (tree_q != rtree_q) | (shx_q != rshx_q) | (acc_q != racc_q) |
	                (lt_q != rlt_q) | (l6_q != rl6_q) | (nar_q != rnar_q);
	reg err, mm;
	always @(posedge clk) begin
		mm <= check & mismatch;
		if (clear)
			err <= 1'b0;
		else if (mm)
			err <= 1'b1;
	end

	reg [26:0] beat;
	always @(posedge clk) beat <= beat + 1'b1;

	assign led = {^shx_x, err, ~err, beat[26]};
endmodule
