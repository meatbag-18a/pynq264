// Data-island decoder (Phase 4): a consumer of the repeater's capture tap
// (hdmi_rx_core tap_isl / tap_isl_start / tap_isl_nib), nothing flows
// back into the passthrough path. hdmi_pkt_ecc frames the 32-character
// packets and corrects them (BCH); hdmi_pkt_parse extracts the audio
// samples, channel status, ACR (N/CTS, sample rate) and the AVI and Audio
// InfoFrames. All in the recovered pixel clock domain; ref_khz is
// quasi-static (synchronise or hold it in the integrating top).
// The tap, rst and clr go through one register stage here (in hdmi_pkt_ecc
// for the tap, with the fanout copies that need the values a clock ahead;
// closure plan A4).
// Sample latency: ~9 clocks after the packet's last character.
// BUG: bench self-test variants, see hdmi_pkt_ecc (1, 2) and hdmi_pkt_parse (3, 4).
module hdmi_island_dec #(
	parameter integer BUG = 0
) (
	input  wire         clk,
	input  wire         rst,
	input  wire         clr,            // clear all counters
	// capture tap
	input  wire         isl,
	input  wire         isl_start,
	input  wire [11:0]  isl_nib,
	input  wire [19:0]  ref_khz,        // TMDS clock in kHz, 0 = unknown (fs_hz/fs_code = 0)
	// audio sample stream (to the audio FIFO)
	output wire         aud_valid,
	output wire [23:0]  aud_l,
	output wire [23:0]  aud_r,
	output wire [10:0]  aud_flags,      // [0] B, [1] V_L, [2] U_L, [3] C_L, [4] parity error L,
	                                    // [5] V_R, [6] U_R, [7] C_R, [8] parity error R,
	                                    // [9] sample_flat, [10] uncorrectable ECC
	// IEC 60958 channel status of the last complete block (bit n = CS bit n)
	output wire [191:0] cs_l,
	output wire [191:0] cs_r,
	output wire         cs_valid,
	// audio clock regeneration
	output wire [19:0]  acr_n,
	output wire [19:0]  acr_cts,
	output wire         acr_valid,
	output wire [19:0]  fs_hz,          // ref_khz * 1000 * N / (128 * CTS)
	output wire [2:0]   fs_code,        // CEA-861 SF: 1 32k, 2 44.1k, 3 48k, 4 88.2k, 5 96k, 6 176.4k, 7 192k
	// InfoFrames: header {HB2, HB1, HB0}; PB0..PB27, PB0 (checksum) in [7:0]
	output wire [23:0]  avi_hdr,
	output wire [223:0] avi_pb,
	output wire         avi_valid,
	output wire [23:0]  aif_hdr,
	output wire [223:0] aif_pb,
	output wire         aif_valid,
	output wire [7:0]   other_type,     // last packet type not otherwise decoded
	// counters (16-bit saturating except cnt_smp; cleared by clr only, they
	// keep counting across rst)
	output wire [15:0]  cnt_pkt,        // packets framed
	output wire [15:0]  cnt_frm,        // framing errors
	output wire [15:0]  cnt_nomark,     // packets continuing an island without a start marker (info)
	output wire [15:0]  cnt_hdr_corr,   // header: one bit corrected
	output wire [15:0]  cnt_hdr_bad,    // header: uncorrectable, packet dropped
	output wire [15:0]  cnt_sub_corr,   // subpacket: one bit corrected
	output wire [15:0]  cnt_sub_bad,    // subpacket: uncorrectable
	output wire [31:0]  cnt_smp,        // samples emitted (wraps)
	output wire [15:0]  cnt_perr,       // IEC 60958 parity errors
	output wire [15:0]  cnt_blk_err,    // B flag missing or early
	output wire [15:0]  cnt_aud_l1,     // layout-1 audio packets dropped
	output wire [15:0]  cnt_acr,
	output wire [15:0]  cnt_acr_bad,
	output wire [15:0]  cnt_avi,
	output wire [15:0]  cnt_avi_bad,
	output wire [15:0]  cnt_aif,
	output wire [15:0]  cnt_aif_bad,
	output wire [15:0]  cnt_null,
	output wire [15:0]  cnt_other
);
	wire         pv, hok;
	wire [23:0]  ph;
	wire [223:0] ps;
	wire [3:0]   sok;
	wire [7:0]   pvg;
	reg          rst_q = 1'b1, clr_q = 1'b0;
	always @(posedge clk) begin
		rst_q <= rst;
		clr_q <= clr;
	end

	hdmi_pkt_ecc #(.BUG(BUG)) ecc (.clk(clk), .rst(rst_q), .rst_nx(rst), .clr(clr_q),
		.isl_nx(isl), .isl_start_nx(isl_start), .isl_nib_nx(isl_nib),
		.pkt_valid(pv), .pkt_valid_g(pvg), .pkt_hdr(ph), .pkt_sub(ps), .pkt_hdr_ok(hok), .pkt_sub_ok(sok),
		.cnt_pkt(cnt_pkt), .cnt_frm(cnt_frm), .cnt_nomark(cnt_nomark), .cnt_hdr_corr(cnt_hdr_corr), .cnt_hdr_bad(cnt_hdr_bad),
		.cnt_sub_corr(cnt_sub_corr), .cnt_sub_bad(cnt_sub_bad));

	hdmi_pkt_parse #(.BUG(BUG)) parse (.clk(clk), .rst(rst_q), .clr(clr_q), .ref_khz(ref_khz),
		.pkt_valid(pv), .pkt_valid_g(pvg), .pkt_hdr(ph), .pkt_sub(ps), .pkt_hdr_ok(hok), .pkt_sub_ok(sok),
		.aud_valid(aud_valid), .aud_l(aud_l), .aud_r(aud_r), .aud_flags(aud_flags),
		.cs_l(cs_l), .cs_r(cs_r), .cs_valid(cs_valid),
		.acr_n(acr_n), .acr_cts(acr_cts), .acr_valid(acr_valid), .fs_hz(fs_hz), .fs_code(fs_code),
		.avi_hdr(avi_hdr), .avi_pb(avi_pb), .avi_valid(avi_valid),
		.aif_hdr(aif_hdr), .aif_pb(aif_pb), .aif_valid(aif_valid), .other_type(other_type),
		.cnt_smp(cnt_smp), .cnt_perr(cnt_perr), .cnt_blk_err(cnt_blk_err), .cnt_aud_l1(cnt_aud_l1),
		.cnt_acr(cnt_acr), .cnt_acr_bad(cnt_acr_bad), .cnt_avi(cnt_avi), .cnt_avi_bad(cnt_avi_bad),
		.cnt_aif(cnt_aif), .cnt_aif_bad(cnt_aif_bad), .cnt_null(cnt_null), .cnt_other(cnt_other));
endmodule
