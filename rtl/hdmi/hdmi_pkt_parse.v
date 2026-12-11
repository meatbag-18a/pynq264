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
// Counters are 16-bit saturating (cnt_smp: 32-bit, wraps), cleared by clr.
module hdmi_pkt_parse (
	input  wire         clk,
	input  wire         rst,
	input  wire         clr,
	input  wire [19:0]  ref_khz,        // TMDS clock in kHz (quasi-static), 0 = unknown
	// from hdmi_pkt_ecc (at least 32 clocks apart)
	input  wire         pkt_valid,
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
	wire [7:0]  pb = sb[8*step +: 8];
	wire [7:0]  sb6 = sp[55:48];
	wire [23:0] sl = sp[23:0], sr = sp[47:24];
	wire        perr_l = ^{sl, sb6[3:0]};
	wire        perr_r = ^{sr, sb6[7:4]};
	wire        sp_ok = ok[step[1:0]];
	wire        b_flag = hb2[4 + step[1:0]];
	// subpackets holding PB0..PB[len] all have good ECC
	wire        if_ok = (iflen <= 6) ? ok[0] : (iflen <= 13) ? &ok[1:0] : (iflen <= 20) ? &ok[2:0] : &ok;
	wire        if_good = (sum == 8'd0) && (iflen <= 27) && if_ok;

	// first subpacket with good ECC (ACR)
	wire [1:0]  acr_j = ok[0] ? 2'd0 : ok[1] ? 2'd1 : ok[2] ? 2'd2 : 2'd3;
	wire [55:0] acr_sp = sb[56*acr_j +: 56];

	// channel status block state
	reg  [191:0] acc_l, acc_r;
	reg  [7:0]   fidx;
	reg          fvalid = 0, expect_b = 0, taint;
	reg          acr_go;

	always @(posedge clk) begin
		aud_valid <= 1'b0;
		acr_go    <= 1'b0;
		if (rst || clr) begin
			cnt_smp <= 0; cnt_perr <= 0; cnt_blk_err <= 0; cnt_aud_l1 <= 0;
			cnt_acr <= 0; cnt_acr_bad <= 0; cnt_avi <= 0; cnt_avi_bad <= 0;
			cnt_aif <= 0; cnt_aif_bad <= 0; cnt_null <= 0; cnt_other <= 0;
		end
		if (rst) begin
			busy <= 1'b0;
			fvalid <= 1'b0; expect_b <= 1'b0;
			cs_valid <= 1'b0; acr_valid <= 1'b0; avi_valid <= 1'b0; aif_valid <= 1'b0;
			other_type <= 8'd0;
		end else if (!busy) begin
			if (pkt_valid && pkt_hdr_ok) begin
				h    <= pkt_hdr;
				sb   <= pkt_sub;
				ok   <= pkt_sub_ok;
				step <= 0;
				sum  <= pkt_hdr[7:0] + pkt_hdr[15:8] + pkt_hdr[23:16];
				busy <= 1'b1;
			end
		end else begin
			step <= step + 5'd1;
			case (ptype)
			8'h02: begin    // audio sample packet
				if (hb1[4]) begin
					cnt_aud_l1 <= inc(cnt_aud_l1);
					busy <= 1'b0;
				end else begin
					if (hb1[step[1:0]]) begin
						aud_valid <= 1'b1;
						aud_l <= sl;
						aud_r <= sr;
						aud_flags <= {!sp_ok, hb2[step[1:0]], perr_r, sb6[6:4], perr_l, sb6[2:0], b_flag};
						cnt_smp <= cnt_smp + 32'd1;
						if (sp_ok && (perr_l || perr_r))
							cnt_perr <= inc(cnt_perr);
						// channel status
						acc_l <= {sb6[2], acc_l[191:1]};
						acc_r <= {sb6[6], acc_r[191:1]};
						if (b_flag) begin
							if (fvalid)
								cnt_blk_err <= inc(cnt_blk_err);   // early B
							fvalid <= 1'b1;
							expect_b <= 1'b0;
							fidx <= 8'd0;
							taint <= !sp_ok;
						end else begin
							if (expect_b)
								cnt_blk_err <= inc(cnt_blk_err);   // missing B
							expect_b <= 1'b0;
							if (fvalid) begin
								fidx <= fidx + 8'd1;
								if (fidx == 8'd190) begin
									fvalid <= 1'b0;
									expect_b <= 1'b1;
									if (!taint && sp_ok) begin
										cs_l <= {sb6[2], acc_l[191:1]};
										cs_r <= {sb6[6], acc_r[191:1]};
										cs_valid <= 1'b1;
									end
								end
								if (!sp_ok)
									taint <= 1'b1;
							end
						end
					end
					if (step == 3)
						busy <= 1'b0;
				end
			end
			8'h01: begin    // audio clock regeneration
				if (|ok) begin
					acr_cts   <= {acr_sp[11:8], acr_sp[23:16], acr_sp[31:24]};
					acr_n     <= {acr_sp[35:32], acr_sp[47:40], acr_sp[55:48]};
					acr_valid <= 1'b1;
					acr_go    <= 1'b1;
					cnt_acr   <= inc(cnt_acr);
				end else
					cnt_acr_bad <= inc(cnt_acr_bad);
				busy <= 1'b0;
			end
			8'h82, 8'h84: begin   // AVI / Audio InfoFrame: checksum one byte per clock
				if (step <= 27) begin
					if (step <= iflen)
						sum <= sum + pb;
				end else begin
					busy <= 1'b0;
					if (ptype == 8'h82) begin
						if (if_good) begin
							avi_hdr <= h; avi_pb <= sb; avi_valid <= 1'b1;
							cnt_avi <= inc(cnt_avi);
						end else
							cnt_avi_bad <= inc(cnt_avi_bad);
					end else begin
						if (if_good) begin
							aif_hdr <= h; aif_pb <= sb; aif_valid <= 1'b1;
							cnt_aif <= inc(cnt_aif);
						end else
							cnt_aif_bad <= inc(cnt_aif_bad);
					end
				end
			end
			8'h00: begin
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

	// ---- sample rate from N/CTS and the TMDS clock:
	// fs = ref_khz * N * 125 / (CTS * 16)
	localparam R_IDLE = 0, R_MUL = 1, R_DIV = 2, R_CLS = 3;
	reg  [1:0]  rs = R_IDLE;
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
				if (ref_khz == 0 || acr_cts == 0) begin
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
			rs <= R_IDLE;
		end
		endcase
		if (rs == R_CLS) begin
			fs_code <= 3'd0;
			if (rq[46:20] == 0) begin
				if (in_tol(rq[19:0], 32000))  fs_code <= 3'd1;
				if (in_tol(rq[19:0], 44100))  fs_code <= 3'd2;
				if (in_tol(rq[19:0], 48000))  fs_code <= 3'd3;
				if (in_tol(rq[19:0], 88200))  fs_code <= 3'd4;
				if (in_tol(rq[19:0], 96000))  fs_code <= 3'd5;
				if (in_tol(rq[19:0], 176400)) fs_code <= 3'd6;
				if (in_tol(rq[19:0], 192000)) fs_code <= 3'd7;
			end
		end
	end
endmodule
