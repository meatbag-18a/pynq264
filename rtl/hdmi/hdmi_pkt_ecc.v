// Data-island packet framing and BCH error correction (HDMI 1.4 §5.2.3.4),
// fed from the capture tap's TERC4 nibbles (rx_decode: `isl` marks island
// characters with the guard bands already removed, `isl_start` the first).
//
// Framing: an island is a whole number of 32-character packets. A packet
// starts at the first character of an island, after 32 characters of the
// previous one, or wherever channel 0 bit 3 is 0 (the start marker). Sources
// differ on where the marker is: some mark every packet, others (the AMD
// GPU of the Phase 3 board run) only the island's first character, so a
// packet that continues an island without a marker is normal; it is
// counted in cnt_nomark for information only. Framing errors (cnt_frm) are
// the genuine violations: no marker on an island's first character, a
// marker inside a packet (the partial packet is dropped, a packet restarts
// there), or an island that ends inside a packet (dropped).
//
// ECC: the header (24 bits + 8 parity on channel 0 bit 2) and each of the
// four subpackets (56 bits + 8 parity, two bits per character on channels
// 1/2) are BCH codes with g(x) = 1 + x^6 + x^7 + x^8, which corrects one bit
// error and detects two. The syndrome (parity recomputed with the
// reflected shift register, XOR the received parity) is accumulated while
// the packet arrives; the header is the same code shortened by 32 bits, so
// one 64-entry syndrome table serves all five words. After the last
// character the packet is copied to a holding queue and corrected one word
// per clock (5 clocks), then presented for one clock on pkt_* (8 clocks
// after its last character on the *_nx inputs, which are registered once
// here). Packets arrive at most every 32 clocks.
//
// Counters are 16-bit saturating, cleared by clr only (not by rst: they
// keep counting across RX resets / mode changes). A packet is reported
// even when its header is uncorrectable (pkt_hdr_ok = 0): consumers drop it.
//
// BUG (bench self-test, sim/hdmi/run.py BENCH_PARAMS): 1 queue word 2 is not
// loaded, 2 queue word 3 does not rotate (one fanout copy of a control wrong).
module hdmi_pkt_ecc #(
	parameter integer BUG = 0
) (
	input  wire         clk,
	input  wire         rst,
	input  wire         rst_nx,       // rst one clock ahead (rst is rst_nx registered)
	input  wire         clr,          // clear counters
	// the tap one clock ahead: registered here (a pipeline stage, with copies of the
	// shift enable)
	input  wire         isl_nx,
	input  wire         isl_start_nx,
	input  wire [11:0]  isl_nib_nx,   // {ch2, ch1, ch0}
	output reg          pkt_valid,
	output wire [7:0]   pkt_valid_g,  // 8 copies of pkt_valid (fanout: one per load group in hdmi_pkt_parse)
	output reg  [23:0]  pkt_hdr,      // {HB2, HB1, HB0}, corrected
	output reg  [223:0] pkt_sub,      // subpacket i = [56*i +: 56] = {SB6..SB0}, corrected
	output reg          pkt_hdr_ok,   // header clean or corrected
	output reg  [3:0]   pkt_sub_ok,   // per subpacket: clean or corrected
	output reg  [15:0]  cnt_pkt,      // packets framed
	output reg  [15:0]  cnt_frm,      // framing errors
	output reg  [15:0]  cnt_nomark,   // packets continuing an island without a start marker (not an error)
	output reg  [15:0]  cnt_hdr_corr, // headers with one bit corrected
	output reg  [15:0]  cnt_hdr_bad,  // headers uncorrectable (packet dropped)
	output reg  [15:0]  cnt_sub_corr, // subpackets with one bit corrected
	output reg  [15:0]  cnt_sub_bad   // subpackets uncorrectable
);
	function [7:0] ecc1;   // one bit through the reflected BCH register
		input [7:0] e;
		input b;
		ecc1 = (e >> 1) ^ ((e[0] ^ b) ? 8'b10000011 : 8'd0);
	endfunction

	// syndrome of a single bit error at position p of a 64-bit codeword
	// (data bits 0..55 in transmission order, parity bits 56..63)
	function [7:0] syn_of;
		input integer p;
		integer j;
		reg [7:0] e;
		begin
			e = 8'd0;
			for (j = 0; j < 56; j = j + 1)
				e = ecc1(e, j == p);
			syn_of = (p >= 56) ? (8'd1 << (p - 56)) : e;
		end
	endfunction

	function [15:0] sat_inc;
		input [15:0] c;
		input [2:0] n;
		sat_inc = ({1'b0, c} + n > 17'hffff) ? 16'hffff : c + n;
	endfunction

	// Input stage (closure plan A4; the tap registers in front of the decoder
	// started the worst pixel-clock paths of CP14, by distance, through the
	// shift enable of the 288 hsr / ssr flops). se_c: isl && !rst, registered
	// from the values one clock ahead, one copy for hsr and one per ssr word.
	reg         isl = 1'b0, isl_start = 1'b0;
	reg  [11:0] isl_nib = 12'd0;
	wire [4:0]  se_c;
	always @(posedge clk) begin
		isl <= isl_nx;  isl_start <= isl_start_nx;  isl_nib <= isl_nib_nx;
	end
	xil_ff_rep #(.N(5)) serep (.clk(clk), .d(isl_nx && !rst_nx), .q(se_c));
	wire [3:0] n0 = isl_nib[3:0], n1 = isl_nib[7:4], n2 = isl_nib[11:8];

	// ---- receive: shift registers + running syndromes
	reg  [4:0]  k = 0;              // characters of the current packet received
	reg         inpkt = 0;
	reg  [31:0] hsr;
	reg  [63:0] ssr [0:3];
	reg  [7:0]  hecc;
	reg  [7:0]  secc [0:3];
	// done: a whole packet is in the shift registers. Six copies (closure plan
	// A4: one done register had 292 sinks, the queue's load select, and was in
	// the CP14 router overuse list): done for the control registers, and the
	// queue's own load / rotate copies below.
	wire        done;
	reg         frm_ev;
	reg         nomark_ev;
	integer i, m;

	wire mark  = ~n0[3];            // packet-start marker
	wire start = isl && (isl_start || mark || !inpkt);
	wire done_n = !rst && isl && !start && k == 5'd31;
	xil_ff_rep #(.N(1)) donerep (.clk(clk), .d(done_n), .q(done));
	always @(posedge clk) begin
		if (se_c[0])
			hsr <= {n0[2], hsr[31:1]};
		for (i = 0; i < 4; i = i + 1)
			if (se_c[1 + i])
				ssr[i] <= {n2[i], n1[i], ssr[i][63:2]};
	end
	always @(posedge clk) begin
		frm_ev    <= 1'b0;
		nomark_ev <= 1'b0;
		if (rst) begin
			inpkt <= 1'b0;
			k     <= 0;
		end else if (isl) begin         // (hsr / ssr shift here: se_c above)
			if (start) begin
				hecc <= ecc1(8'd0, n0[2]);
				for (i = 0; i < 4; i = i + 1)
					secc[i] <= ecc1(ecc1(8'd0, n1[i]), n2[i]);
				k     <= 5'd1;
				inpkt <= 1'b1;
				// no marker on the island's first character, or a marker inside a
				// packet (the partial packet is dropped); a packet that follows the
				// previous one in the same island needs no marker
				frm_ev    <= (isl_start && !mark) || inpkt;
				nomark_ev <= !isl_start && !mark && !inpkt;
			end else begin
				if (k < 24)
					hecc <= ecc1(hecc, n0[2]);
				if (k < 28)
					for (i = 0; i < 4; i = i + 1)
						secc[i] <= ecc1(ecc1(secc[i], n1[i]), n2[i]);
				k <= k + 5'd1;
				if (k == 31)        // (done is set here: donerep above)
					inpkt <= 1'b0;
			end
		end else if (inpkt) begin
			// island ended inside a packet
			inpkt    <= 1'b0;
			k        <= 0;
			frm_ev   <= 1'b1;
		end
	end

	// ---- correction queue: word 0 = header (padded to 64 bits), 1..4 = subpackets
	reg  [63:0] q [0:4];
	reg  [7:0]  qs [0:4];
	reg  [2:0]  cstep = 0;          // 0 idle, 1..5 correcting word cstep-1 (at the queue head)
	reg  [4:0]  qok;                // per word, shifted in as processed
	reg  [2:0]  ncorr, nbad;        // subpacket events in this packet
	reg         hcorr, hbad;

	wire [63:0] match;
	genvar g;
	generate for (g = 0; g < 64; g = g + 1) begin : st
		localparam [7:0] SP = syn_of(g);
		// header: bits 0..31 are padding and cannot be in error
		assign match[g] = (qs[0] == SP) && !(cstep == 1 && g < 32);
	end endgenerate
	// correctable syndromes as 256-entry tables (an 8-input function: one
	// LUT6/MUXF7/MUXF8 level, instead of OR-ing the 64 comparators above)
	function [255:0] fix_set;
		input integer first;
		integer p;
		begin
			fix_set = 256'd0;
			for (p = first; p < 64; p = p + 1)
				fix_set[syn_of(p)] = 1'b1;
		end
	endfunction
	localparam [255:0] FIX_SUB = fix_set(0);
	localparam [255:0] FIX_HDR = fix_set(32);
	wire syn_zero = (qs[0] == 8'd0);
	wire fixable  = (cstep == 1) ? FIX_HDR[qs[0]] : FIX_SUB[qs[0]];
	wire w_ok     = syn_zero || fixable;

	// The queue words (360 flops) load and rotate on per-word registered
	// copies of the two controls, with the same updates as the control chain
	// below (hold in reset, load at done, else rotate while cstep != 0):
	//   ld_c[m]  = done && !rst
	//   rc_c[m]  = cstep != 0 && !done && !rst
	// each set from the next values (cs_nz_n: cstep's next-state expression
	// below; rst_nx).
	wire       cs_nz_n = !rst && (done || (cstep != 0 && cstep != 5 && cstep != 7));
	wire [4:0] ld_c, rc_c;
	xil_ff_rep #(.N(5)) ldrep (.clk(clk), .d(done_n && !rst_nx), .q(ld_c));
	xil_ff_rep #(.N(5)) rcrep (.clk(clk), .d(cs_nz_n && !done_n && !rst_nx), .q(rc_c));
	wire [4:0] q_ld  = ld_c & ~((BUG == 1) ? 5'b00100 : 5'd0);
	wire [4:0] q_rot = rc_c & ~((BUG == 2) ? 5'b01000 : 5'd0);
	always @(posedge clk) begin
		for (m = 0; m < 5; m = m + 1)
			if (q_ld[m]) begin
				q[m]  <= (m == 0) ? {hsr, 32'd0} : ssr[m == 0 ? 0 : m - 1];
				qs[m] <= (m == 0) ? hecc ^ hsr[31:24] : secc[m == 0 ? 0 : m - 1] ^ ssr[m == 0 ? 0 : m - 1][63:56];
			end else if (q_rot[m]) begin
				// rotate: corrected head goes to the tail
				q[m]  <= (m == 4) ? q[0] ^ match : q[m == 4 ? 0 : m + 1];
				qs[m] <= qs[m == 4 ? 0 : m + 1];
			end
	end
	xil_ff_rep #(.N(8)) pvrep (.clk(clk), .d(!rst && !done && cstep == 5), .q(pkt_valid_g));
	always @(posedge clk) begin
		pkt_valid <= 1'b0;
		if (rst)
			cstep <= 0;
		else if (done) begin
			cstep <= 3'd1;
			ncorr <= 0;
			nbad  <= 0;
		end else if (cstep != 0) begin
			qok   <= {w_ok, qok[4:1]};
			if (cstep == 1) begin
				hcorr <= !syn_zero && fixable;
				hbad  <= !w_ok;
			end else begin
				ncorr <= ncorr + (!syn_zero && fixable);
				nbad  <= nbad + !w_ok;
			end
			if (cstep == 5) begin
				cstep <= 0;
				pkt_valid <= 1'b1;
			end else
				cstep <= cstep + 3'd1;
		end
	end
	// after the fifth step the queue is back in order (registered outputs below
	// read it one clock later, when pkt_valid is high)
	always @(*) begin
		pkt_hdr    = q[0][55:32];
		pkt_hdr_ok = qok[0];
		pkt_sub_ok = qok[4:1];
		pkt_sub    = {q[4][55:0], q[3][55:0], q[2][55:0], q[1][55:0]};
	end

	// ---- counters
	initial begin
		cnt_pkt = 0; cnt_frm = 0; cnt_nomark = 0;
		cnt_hdr_corr = 0; cnt_hdr_bad = 0; cnt_sub_corr = 0; cnt_sub_bad = 0;
	end
	always @(posedge clk) begin
		if (clr) begin
			cnt_pkt <= 0; cnt_frm <= 0; cnt_nomark <= 0;
			cnt_hdr_corr <= 0; cnt_hdr_bad <= 0;
			cnt_sub_corr <= 0; cnt_sub_bad <= 0;
		end else begin
			if (frm_ev)
				cnt_frm <= sat_inc(cnt_frm, 3'd1);
			if (nomark_ev)
				cnt_nomark <= sat_inc(cnt_nomark, 3'd1);
			if (pkt_valid) begin
				cnt_pkt      <= sat_inc(cnt_pkt, 3'd1);
				cnt_hdr_corr <= sat_inc(cnt_hdr_corr, {2'd0, hcorr});
				cnt_hdr_bad  <= sat_inc(cnt_hdr_bad, {2'd0, hbad});
				cnt_sub_corr <= sat_inc(cnt_sub_corr, ncorr);
				cnt_sub_bad  <= sat_inc(cnt_sub_bad, nbad);
			end
		end
	end
endmodule
