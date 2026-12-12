// Data-island packet parser (HDMI 1.4 §5.3, CEA-861), behind hdmi_pkt_ecc.
// Packets with an uncorrectable header are ignored (counted upstream).
//
// - Audio Sample Packet (0x02), 2-channel layout 0: one L/R sample pair per
//   subpacket flagged in sample_present, emitted one per clock on aud_*.
//   A subpacket with an uncorrectable ECC error is still emitted, as
//   received, with flag AF_ECC so the sample count stays right. Layout 1
//   (multichannel) packets are counted and dropped (PLAN: 2-channel only).
//   IEC 60958 parity (even over sample, V, U, C, P) is checked per
//   subframe. The channel status bits (C) are collected per channel over
//   the 192-frame block that starts at a B flag; a complete clean block is
//   latched into cs_l / cs_r (bit n = channel status bit n).
// - ACR (0x01): N and CTS from the first subpacket with good ECC. With
//   the TMDS clock in kHz on ref_khz, fs = ref_khz * 1000 * N / (128 * CTS)
//   is computed (sequential multiply and divide, ~70 clocks) into fs_hz,
//   and fs_code = the nearest standard rate within 1 %, coded like the
//   CEA-861 Audio InfoFrame SF field: 1 = 32k, 2 = 44.1k, 3 = 48k,
//   4 = 88.2k, 5 = 96k, 6 = 176.4k, 7 = 192k, 0 = none / unknown.
// - AVI (0x82) and Audio (0x84) InfoFrames: header and PB0..PB27 stored
//   when the checksum (HB0 + HB1 + HB2 + PB0..PB[length] = 0 mod 256) is
//   right and the subpackets holding PB0..PB[length] have good ECC.
// - Null packets (0x00) and any other type are counted; the last other
//   type is kept in other_type.
// Counters are 16-bit saturating (cnt_smp: 32-bit, wraps), cleared by clr
// only: they keep counting across RX resets (mode changes), while rst
// clears the valid flags (they describe the stream since the last reset).
//
// BUG (bench self-test, sim/hdmi/run.py BENCH_PARAMS): 3 sb of subpacket 1 is
// not loaded, 4 pbs of subpacket 0 is not loaded (one fanout copy wrong).
module hdmi_pkt_parse #(
	parameter integer BUG = 0
) (
	input  wire         clk,
	input  wire         rst,
	input  wire         clr,
	input  wire [19:0]  ref_khz,        // TMDS clock in kHz (quasi-static), 0 = unknown
	// from hdmi_pkt_ecc (at least 32 clocks apart)
	input  wire         pkt_valid,
	input  wire [7:0]   pkt_valid_g,    // copies of pkt_valid: [i] loads sb, [4 + i] pbs, subpacket i
	input  wire [23:0]  pkt_hdr,
	input  wire [223:0] pkt_sub,
	input  wire         pkt_hdr_ok,
	input  wire [3:0]   pkt_sub_ok,
	// audio sample stream
	output reg          aud_valid,
	output reg  [23:0]  aud_l,
	output reg  [23:0]  aud_r,
	output reg  [10:0]  aud_flags,      // see AF_* below
	// IEC 60958 channel status
	output reg  [191:0] cs_l,
	output reg  [191:0] cs_r,
	output reg          cs_valid,       // a complete block has been latched
	// ACR
	output reg  [19:0]  acr_n,
	output reg  [19:0]  acr_cts,
	output reg          acr_valid,
	output reg  [19:0]  fs_hz,
	output reg  [2:0]   fs_code,
	// InfoFrames: {HB2, HB1, HB0}, PB0..PB27 (PB0 = checksum in [7:0])
	output reg  [23:0]  avi_hdr,
	output reg  [223:0] avi_pb,
	output reg          avi_valid,
	output reg  [23:0]  aif_hdr,
	output reg  [223:0] aif_pb,
	output reg          aif_valid,
	output reg  [7:0]   other_type,
	// counters
	output reg  [31:0]  cnt_smp,        // samples emitted
	output reg  [15:0]  cnt_perr,       // IEC 60958 parity errors (subframes with good ECC)
	output reg  [15:0]  cnt_blk_err,    // B flag missing after frame 191, or early
	output reg  [15:0]  cnt_aud_l1,     // layout-1 audio packets dropped
	output reg  [15:0]  cnt_acr,
	output reg  [15:0]  cnt_acr_bad,    // ACR with no good subpacket
	output reg  [15:0]  cnt_avi,
	output reg  [15:0]  cnt_avi_bad,    // checksum, length or ECC
	output reg  [15:0]  cnt_aif,
	output reg  [15:0]  cnt_aif_bad,
	output reg  [15:0]  cnt_null,
	output reg  [15:0]  cnt_other
);
	// aud_flags bits
	localparam AF_B = 0,                         // frame 0 of a channel status block
	           AF_VL = 1, AF_UL = 2, AF_CL = 3, AF_PERR_L = 4,
	           AF_VR = 5, AF_UR = 6, AF_CR = 7, AF_PERR_R = 8,
	           AF_FLAT = 9,                      // sample_flat set for this subpacket
	           AF_ECC = 10;                      // uncorrectable subpacket, data as received

	function [15:0] inc;
		input [15:0] c;
		inc = (c == 16'hffff) ? c : c + 16'd1;
	endfunction

	// ---- packet sequencer
	reg         busy = 0;
	reg  [4:0]  step;
	reg  [23:0] h;
	reg  [223:0] sb;
	reg  [3:0]  ok;
	reg  [7:0]  sum;
	wire [7:0]  ptype = h[7:0];
	wire [7:0]  hb1 = h[15:8], hb2 = h[23:16];
	wire [4:0]  iflen = hb2[4:0];
	wire [55:0] sp = sb[56*step[1:0] +: 56];
	reg  [223:0] pbs;                    // sb shifted one byte per step: pb = PB[step]
	wire [7:0]  pb = pbs[7:0];
	reg         st28;                    // high while step == 28 (registered decode)
	wire [7:0]  sb6 = sp[55:48];
	wire [23:0] sl = sp[23:0], sr = sp[47:24];
	wire        perr_l = ^{sl, sb6[3:0]};
	wire        perr_r = ^{sr, sb6[7:4]};
	wire        sp_ok = ok[step[1:0]];
	wire        b_flag = hb2[4 + step[1:0]];
	// subpackets holding PB0..PB[len] all have good ECC
	wire        if_ok = (iflen <= 6) ? ok[0] : (iflen <= 13) ? &ok[1:0] : (iflen <= 20) ? &ok[2:0] : &ok;
	// checksum verdict registered at step 27 from the sum including that step's
	// byte, used at step 28 (timing: it gates the 248-bit InfoFrame copies)
	wire [7:0]  sum_nx = sum + ((step <= iflen) ? pb : 8'd0);
	reg         if_good;

	// first subpacket with good ECC (ACR)
	wire [1:0]  acr_j = ok[0] ? 2'd0 : ok[1] ? 2'd1 : ok[2] ? 2'd2 : 2'd3;
	wire [55:0] acr_sp = sb[56*acr_j +: 56];

	// channel status block state
	reg  [191:0] acc_l, acc_r;
	reg  [7:0]   fidx;
	reg          fvalid = 0, expect_b = 0, taint;
	reg          acr_go;
	reg          cts_zero = 1'b1;
	// packet type, decoded when the packet is loaded (timing)
	reg          t_aud, t_acr, t_if, t_avi, t_null;
	reg          cs_go = 1'b0;          // channel status block complete: copy next clock
	reg          avi_go = 1'b0, aif_go = 1'b0;   // good InfoFrame: copy at step 28 (registered enable)
	initial begin
		cnt_smp = 0; cnt_perr = 0; cnt_blk_err = 0; cnt_aud_l1 = 0;
		cnt_acr = 0; cnt_acr_bad = 0; cnt_avi = 0; cnt_avi_bad = 0;
		cnt_aif = 0; cnt_aif_bad = 0; cnt_null = 0; cnt_other = 0;
	end
	always @(posedge clk) begin         // wide copies, enabled by one flop each, no reset
		if (avi_go) begin
			avi_hdr <= h;
			avi_pb  <= sb;
		end
		if (aif_go) begin
			aif_hdr <= h;
			aif_pb  <= sb;
		end
	end

	always @(posedge clk) begin
		aud_valid <= 1'b0;
		acr_go    <= 1'b0;
		avi_go    <= 1'b0;
		aif_go    <= 1'b0;
		if (clr) begin
			cnt_aud_l1 <= 0;
			cnt_acr <= 0; cnt_acr_bad <= 0; cnt_avi <= 0; cnt_avi_bad <= 0;
			cnt_aif <= 0; cnt_aif_bad <= 0; cnt_null <= 0; cnt_other <= 0;
		end
		if (rst) begin
			busy <= 1'b0;
			acr_valid <= 1'b0; avi_valid <= 1'b0; aif_valid <= 1'b0;
			other_type <= 8'd0;
		end else if (!busy) begin
			if (pkt_valid && pkt_hdr_ok) begin
				h    <= pkt_hdr;
				t_aud  <= pkt_hdr[7:0] == 8'h02;
				t_acr  <= pkt_hdr[7:0] == 8'h01;
				t_if   <= pkt_hdr[7:0] == 8'h82 || pkt_hdr[7:0] == 8'h84;
				t_avi  <= pkt_hdr[7:0] == 8'h82;
				t_null <= pkt_hdr[7:0] == 8'h00;
				st28 <= 1'b0;                 // (sb and pbs: loaded below)
				ok   <= pkt_sub_ok;
				step <= 0;
				sum  <= pkt_hdr[7:0] + pkt_hdr[15:8] + pkt_hdr[23:16];
				busy <= 1'b1;
			end
		end else begin
			step <= step + 5'd1;
			st28 <= step == 5'd27;
			case (1'b1)
			t_aud: begin    // audio sample packet
				if (hb1[4]) begin
					cnt_aud_l1 <= inc(cnt_aud_l1);
					busy <= 1'b0;
				end else begin
					if (hb1[step[1:0]]) begin
						aud_valid <= 1'b1;
						aud_l <= sl;
						aud_r <= sr;
						aud_flags <= {!sp_ok, hb2[step[1:0]], perr_r, sb6[6:4], perr_l, sb6[2:0], b_flag};
					end
					if (step == 3)
						busy <= 1'b0;
				end
			end
			t_acr: begin    // audio clock regeneration
				if (|ok) begin
					acr_cts   <= {acr_sp[11:8], acr_sp[23:16], acr_sp[31:24]};
					cts_zero  <= {acr_sp[11:8], acr_sp[23:16], acr_sp[31:24]} == 20'd0;
					acr_n     <= {acr_sp[35:32], acr_sp[47:40], acr_sp[55:48]};
					acr_valid <= 1'b1;
					acr_go    <= 1'b1;
					cnt_acr   <= inc(cnt_acr);
				end else
					cnt_acr_bad <= inc(cnt_acr_bad);
				busy <= 1'b0;
			end
			t_if: begin   // AVI / Audio InfoFrame: checksum one byte per clock
				if (!st28) begin
					sum <= sum_nx;
					if (step == 27) begin
						if_good <= (sum_nx == 8'd0) && (iflen <= 27) && if_ok;
						avi_go  <= t_avi && (sum_nx == 8'd0) && (iflen <= 27) && if_ok;
						aif_go  <= !t_avi && (sum_nx == 8'd0) && (iflen <= 27) && if_ok;
					end
				end else begin
					busy <= 1'b0;
					if (t_avi) begin
						if (if_good) begin
							avi_valid <= 1'b1;          // bytes: copied by avi_go below
							cnt_avi <= inc(cnt_avi);
						end else
							cnt_avi_bad <= inc(cnt_avi_bad);
					end else begin
						if (if_good) begin
							aif_valid <= 1'b1;
							cnt_aif <= inc(cnt_aif);
						end else
							cnt_aif_bad <= inc(cnt_aif_bad);
					end
				end
			end
			t_null: begin
				cnt_null <= inc(cnt_null);
				busy <= 1'b0;
			end
			default: begin
				cnt_other <= inc(cnt_other);
				other_type <= ptype;
				busy <= 1'b0;
			end
			endcase
		end
	end

	// The packet's 448 subpacket flops (sb, pbs), per subpacket on a copy of
	// pkt_valid (closure plan A4: the one load enable had 250 sinks and
	// started the worst pixel-clock paths in CP14). Same updates as in the
	// sequencer above: load when a good packet is taken (not in reset, not
	// busy), pbs shifts a byte per step while busy.
	wire       ld_q = !rst && !busy && pkt_hdr_ok;
	wire [7:0] ld_g = pkt_valid_g & {8{ld_q}} & ~((BUG == 3) ? 8'h02 : (BUG == 4) ? 8'h10 : 8'h00);
	wire [223:0] pbs_sh = pbs >> 8;
	integer gi;
	always @(posedge clk)
		for (gi = 0; gi < 4; gi = gi + 1) begin
			if (ld_g[gi])
				sb[56*gi +: 56] <= pkt_sub[56*gi +: 56];
			if (ld_g[4 + gi])
				pbs[56*gi +: 56] <= pkt_sub[56*gi +: 56];
			else if (!rst && busy)
				pbs[56*gi +: 56] <= pbs_sh[56*gi +: 56];
		end

	// ---- per-sample bookkeeping, one clock after the sample, from the registered
	// sample and flags only (timing: keeps the subpacket mux off these enables):
	// sample and parity-error counters, B-flag tracking, channel status blocks
	wire s_ok = !aud_flags[AF_ECC];
	wire s_b  = aud_flags[AF_B];
	always @(posedge clk) begin
		cs_go <= 1'b0;
		if (cs_go) begin                     // acc_* hold the complete block now
			cs_l <= acc_l;
			cs_r <= acc_r;
			cs_valid <= 1'b1;
		end
		if (clr) begin
			cnt_smp <= 0; cnt_perr <= 0; cnt_blk_err <= 0;
		end
		if (rst) begin
			fvalid <= 1'b0; expect_b <= 1'b0;
			cs_valid <= 1'b0;
		end else if (aud_valid) begin
			cnt_smp <= cnt_smp + 32'd1;
			if (s_ok && (aud_flags[AF_PERR_L] || aud_flags[AF_PERR_R]))
				cnt_perr <= inc(cnt_perr);
			acc_l <= {aud_flags[AF_CL], acc_l[191:1]};
			acc_r <= {aud_flags[AF_CR], acc_r[191:1]};
			if (s_b) begin
				if (fvalid)
					cnt_blk_err <= inc(cnt_blk_err);   // early B
				fvalid <= 1'b1;
				expect_b <= 1'b0;
				fidx <= 8'd0;
				taint <= !s_ok;
			end else begin
				if (expect_b)
					cnt_blk_err <= inc(cnt_blk_err);   // missing B
				expect_b <= 1'b0;
				if (fvalid) begin
					fidx <= fidx + 8'd1;
					if (fidx == 8'd190) begin
						fvalid <= 1'b0;
						expect_b <= 1'b1;
						if (!taint && s_ok)
							cs_go <= 1'b1;
					end
					if (!s_ok)
						taint <= 1'b1;
				end
			end
		end
	end

	// ---- sample rate from N/CTS and the TMDS clock:
	// fs = ref_khz * N * 125 / (CTS * 16)
	localparam R_IDLE = 0, R_MUL = 1, R_DIV = 2, R_CLS = 3, R_ENC = 4;
	reg  [2:0]  rs = R_IDLE;
	reg         ref_zero = 1'b1;        // registered zero tests (timing)
	reg  [6:0]  tol;                    // in tolerance of 32k .. 192k (R_CLS -> R_ENC)
	reg         ovr;
	reg  [5:0]  rcnt;
	reg  [46:0] racc;           // product, then dividend (shifted out MSB first)
	reg  [39:0] ra;
	reg  [19:0] rb;
	reg  [24:0] rrem;
	reg  [23:0] rden;
	reg  [46:0] rq;
	wire [24:0] rsh = {rrem[23:0], racc[46]};
	function in_tol;            // f within 1 % of nominal F
		input [19:0] f;
		input integer F;
		in_tol = (f >= F - F / 100) && (f <= F + F / 100);
	endfunction
	always @(posedge clk) begin
		if (rst) begin
			rs <= R_IDLE;
			fs_hz <= 0;
			fs_code <= 0;
		end else case (rs)
		R_IDLE:
			if (acr_go) begin
				if (ref_zero || cts_zero) begin
					fs_hz <= 0;
					fs_code <= 0;
				end else begin
					racc <= 0;
					ra   <= {20'd0, ref_khz};
					rb   <= acr_n;
					rden <= {acr_cts, 4'd0};
					rcnt <= 0;
					rs   <= R_MUL;
				end
			end
		R_MUL: begin
			if (rb[0])
				racc <= racc + ra;
			ra <= ra << 1;
			rb <= rb >> 1;
			rcnt <= rcnt + 6'd1;
			if (rcnt == 19) begin
				rcnt <= 0;
				rrem <= 0;
				rs   <= R_DIV;
			end
		end
		R_DIV: begin
			if (rcnt == 0)
				racc <= (racc << 7) - (racc << 2) + racc;   // x125
			else begin
				racc <= racc << 1;
				if (rsh >= {1'b0, rden}) begin
					rrem <= rsh - {1'b0, rden};
					rq   <= {rq[45:0], 1'b1};
				end else begin
					rrem <= rsh;
					rq   <= {rq[45:0], 1'b0};
				end
			end
			rcnt <= rcnt + 6'd1;
			if (rcnt == 47)
				rs <= R_CLS;
		end
		R_CLS: begin
			fs_hz <= (rq[46:20] != 0) ? 20'hfffff : rq[19:0];
			ovr   <= rq[46:20] != 0;
			tol   <= {in_tol(rq[19:0], 192000), in_tol(rq[19:0], 176400), in_tol(rq[19:0], 96000),
			          in_tol(rq[19:0], 88200), in_tol(rq[19:0], 48000), in_tol(rq[19:0], 44100),
			          in_tol(rq[19:0], 32000)};
			rs <= R_ENC;
		end
		R_ENC: begin
			fs_code <= ovr ? 3'd0 : tol[6] ? 3'd7 : tol[5] ? 3'd6 : tol[4] ? 3'd5 : tol[3] ? 3'd4 :
			           tol[2] ? 3'd3 : tol[1] ? 3'd2 : tol[0] ? 3'd1 : 3'd0;
			rs <= R_IDLE;
		end
		default: rs <= R_IDLE;
		endcase
	end
	always @(posedge clk)
		ref_zero <= ref_khz == 20'd0;
endmodule
