// HDMI source core (Phase 1): video timing, test pattern, 1 kHz tone and
// a data island in every horizontal blanking interval, TMDS encoded.
// Output: three 10-bit symbols per pixel clock for the serialisers.
//
// Island layout per line (S = H_ACT + 10): preamble S..S+7, leading guard
// S+8..S+9, two packets S+10..S+73, trailing guard S+74..S+75. Packet slot
// 0 carries an audio sample when one is pending, slot 1 the AVI InfoFrame
// (line 0), Audio InfoFrame (line 1) or ACR (every 64th line); otherwise
// null packets. The video preamble and guard band end each line that is
// followed by an active line.
module hdmi_tx_core #(
	parameter integer H_ACT = 1920, H_FP = 88, H_SYNC = 44, H_BP = 148,
	parameter integer V_ACT = 1080, V_FP = 4,  V_SYNC = 5,  V_BP = 36,
	parameter integer H_POL = 1, V_POL = 1,
	parameter integer VIC = 16,                 // 16 = 1080p60, 4 = 720p60
	parameter integer ACR_N = 6144, ACR_CTS = 148500,
	parameter integer ACC_INC = 4, ACC_MOD = 12375,
	parameter integer DVI = 0,                  // 1: no preambles, guards or islands
	parameter integer SIM_SMALL = 0             // cocotb: small raster, fast audio
) (
	input  wire       clk,
	input  wire       rst,
	output wire [9:0] q0,
	output wire [9:0] q1,
	output wire [9:0] q2
);
	`include "tmds_fn.vh"

	localparam integer HA = SIM_SMALL ? 32  : H_ACT;
	localparam integer HF = SIM_SMALL ? 40  : H_FP;
	localparam integer HS = SIM_SMALL ? 20  : H_SYNC;
	localparam integer HB = SIM_SMALL ? 60  : H_BP;
	localparam integer VA = SIM_SMALL ? 6   : V_ACT;
	localparam integer VF = SIM_SMALL ? 2   : V_FP;
	localparam integer VS = SIM_SMALL ? 2   : V_SYNC;
	localparam integer VB = SIM_SMALL ? 3   : V_BP;
	localparam integer AI = SIM_SMALL ? 1   : ACC_INC;
	localparam integer AM = SIM_SMALL ? 200 : ACC_MOD;
	localparam integer HT = HA + HF + HS + HB;
	localparam integer S  = HA + 10;

	// ---- timing
	wire [11:0] x, y;
	wire de, hs_i, vs_i, nla;
	video_timing #(.H_ACT(HA), .H_FP(HF), .H_SYNC(HS), .H_BP(HB), .V_ACT(VA), .V_FP(VF), .V_SYNC(VS), .V_BP(VB))
		vt (.clk(clk), .rst(rst), .x(x), .y(y), .de(de), .hs(hs_i), .vs(vs_i), .next_line_active(nla));
	wire hs = H_POL ? hs_i : ~hs_i;
	wire vs = V_POL ? vs_i : ~vs_i;
	wire frame_tick = (x == 0) && (y == 0);

	// ---- pattern
	wire [23:0] rgb;
	test_pattern #(.H_ACT(HA), .V_ACT(VA)) tp (.clk(clk), .x(x), .y(y), .frame_tick(frame_tick), .rgb(rgb));

	// ---- audio
	wire        a_tick;
	wire [23:0] a_sample;
	wire [7:0]  a_frame;
	audio_tone #(.ACC_INC(AI), .ACC_MOD(AM)) tone (.clk(clk), .tick(a_tick), .sample(a_sample), .frame(a_frame));
	reg a_pend = 0;

	// ---- packet contents
	function [7:0] if_csum;   // InfoFrame checksum over header + 13/10 payload bytes
		input [23:0] h;
		input [103:0] pb;      // PB1..PB13, PB1 in bits 7:0
		integer j;
		reg [7:0] s;
		begin
			s = h[7:0] + h[15:8] + h[23:16];
			for (j = 0; j < 13; j = j + 1)
				s = s + pb[8*j +: 8];
			if_csum = 8'd0 - s;
		end
	endfunction
	localparam [23:0]  AVI_HDR = {8'h0d, 8'h02, 8'h82};
	localparam [103:0] AVI_PB  = {64'd0, 8'h00, VIC[7:0], 8'h08, 8'h28, 8'h10};  // PB5..PB1
	localparam [23:0]  AIF_HDR = {8'h0a, 8'h01, 8'h84};
	localparam [103:0] AIF_PB  = {96'd0, 8'h01};
	localparam [223:0] AVI_SUB = {112'd0, AVI_PB[103:56], AVI_PB[55:0], if_csum(AVI_HDR, AVI_PB)};
	localparam [223:0] AIF_SUB = {112'd0, AIF_PB[103:56], AIF_PB[55:0], if_csum(AIF_HDR, AIF_PB)};
	localparam [55:0]  ACR_SB  = {ACR_N[7:0], ACR_N[15:8], 4'd0, ACR_N[19:16],
	                              ACR_CTS[7:0], ACR_CTS[15:8], 4'd0, ACR_CTS[19:16], 8'd0};

	// IEC 60958 channel status (consumer, PCM, copy permitted, 48 kHz, 24-bit)
	wire cs = (a_frame == 2) || (a_frame == 25) || (a_frame == 32) || (a_frame == 33) || (a_frame == 35);
	wire par = ^{a_sample, cs};           // even parity over sample, V=0, U=0, C
	wire [7:0]  sb6 = {par, cs, 1'b0, 1'b0, par, cs, 1'b0, 1'b0};
	wire [23:0] aud_hdr = {3'b000, (a_frame == 0), 4'b0000, 8'h01, 8'h02};
	wire [223:0] aud_sub = {168'd0, sb6, a_sample, a_sample};

	reg [5:0] line_cnt = 0;
	wire slot0_load = (x == S + 9);
	wire slot1_load = (x == S + 10 + 31);
	reg  [23:0]  p_hdr;
	reg  [223:0] p_sub;
	reg          p_is_audio;
	always @(*) begin
		p_hdr = 24'd0;
		p_sub = 224'd0;
		p_is_audio = 1'b0;
		if (slot0_load) begin
			if (a_pend) begin
				p_hdr = aud_hdr;
				p_sub = aud_sub;
				p_is_audio = 1'b1;
			end
		end else if (y == 0) begin
			p_hdr = AVI_HDR;
			p_sub = AVI_SUB;
		end else if (y == 1) begin
			p_hdr = AIF_HDR;
			p_sub = AIF_SUB;
		end else if (line_cnt == 0) begin
			p_hdr = 24'h000001;
			p_sub = {4{ACR_SB}};
		end
	end
	wire in_isl  = (x >= S + 10) && (x < S + 74);
	wire p_load  = !DVI && (slot0_load || slot1_load);
	wire p_step  = in_isl && !slot1_load;
	wire p_hbit, p_first;
	wire [3:0] p_ch1, p_ch2;
	hdmi_packet pk (.clk(clk), .load(p_load), .step(p_step), .hdr(p_hdr), .sub(p_sub),
		.hbit(p_hbit), .first(p_first), .ch1(p_ch1), .ch2(p_ch2));

	always @(posedge clk) begin
		if (x == HT - 1)
			line_cnt <= line_cnt + 6'd1;
		if (a_tick)
			a_pend <= 1'b1;
		else if (p_load && p_is_audio)
			a_pend <= 1'b0;
	end

	// ---- per-pixel symbol selection (stage B registers)
	reg [2:0] mode;
	reg [1:0] c1, c2;
	reg [3:0] t0, t1, t2;
	reg [23:0] rgb_b;
	reg hs_b, vs_b;
	always @(posedge clk) begin
		hs_b  <= hs;
		vs_b  <= vs;
		rgb_b <= rgb;
		c1 <= 2'b00;
		c2 <= 2'b00;
		t0 <= {2'b11, vs, hs};
		t1 <= p_ch1;
		t2 <= p_ch2;
		if (de)
			mode <= M_VIDEO;
		else if (DVI)
			mode <= M_CTRL;
		else if (x >= S && x < S + 8) begin
			mode <= M_CTRL; c1 <= 2'b01; c2 <= 2'b01;
		end else if ((x >= S + 8 && x < S + 10) || (x >= S + 74 && x < S + 76))
			mode <= M_DGUARD;
		else if (in_isl) begin
			mode <= M_ISLAND;
			t0 <= {~p_first, p_hbit, vs, hs};
		end else if (nla && x >= HT - 10 && x < HT - 2) begin
			mode <= M_CTRL; c1 <= 2'b01;
		end else if (nla && x >= HT - 2)
			mode <= M_VGUARD;
		else
			mode <= M_CTRL;
	end

	// channel 0 = blue (+ syncs), 1 = green, 2 = red
	tmds_encode #(.CHANNEL(0)) e0 (.clk(clk), .mode(mode), .d(rgb_b[7:0]),   .c({vs_b, hs_b}), .terc(t0), .q(q0));
	tmds_encode #(.CHANNEL(1)) e1 (.clk(clk), .mode(mode), .d(rgb_b[15:8]),  .c(c1), .terc(t1), .q(q1));
	tmds_encode #(.CHANNEL(2)) e2 (.clk(clk), .mode(mode), .d(rgb_b[23:16]), .c(c2), .terc(t2), .q(q2));
endmodule
