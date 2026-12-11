// Decodes the deskewed TMDS lanes into the capture tap: video pixels with
// DE/HSYNC/VSYNC, and data-island TERC4 nibbles. Period detection follows
// HDMI 1.4 §5.2: a run of >= 8 identical preamble characters (CTL0..3 on
// channels 1/2) announces a video period (1000) or a data island (1010);
// the 2-character guard bands that follow are skipped. With no preamble
// the stream is treated as DVI (video starts at the first non-control
// character). Also counts per-lane invalid symbols (anywhere) and
// disparity errors (video periods: the received character differs from
// what the encoder would send for that byte and running disparity).
// Nothing here feeds the passthrough path.
module rx_decode (
	input  wire        clk,
	input  wire        en,          // deskew locked
	input  wire [9:0]  s0, s1, s2,
	// capture tap (registered, 2 clocks after s*)
	output reg         de,
	output reg         hsync,
	output reg         vsync,
	output reg  [23:0] rgb,         // {r = ch2, g = ch1, b = ch0}
	output reg         isl,         // island character (not guard band)
	output reg  [11:0] isl_nib,     // {ch2, ch1, ch0} TERC4 nibbles
	output reg         isl_start,   // first character of an island
	output reg         hdmi_mode,   // a preamble has been seen recently
	// error strobes (one per lane)
	output reg  [2:0]  err_invalid,
	output reg  [2:0]  err_disp
);
	`include "tmds_fn.vh"

	wire [2:0] c_ctrl, c_terc, c_vid, c_inv;
	wire [1:0] cc [0:2];
	wire [3:0] ct [0:2];
	wire [7:0] cd [0:2];
	wire [9:0] sv [0:2];
	assign sv[0] = s0; assign sv[1] = s1; assign sv[2] = s2;
	genvar i;
	generate for (i = 0; i < 3; i = i + 1) begin : cl
		tmds_classify c (.s(sv[i]), .is_ctrl(c_ctrl[i]), .ctrl(cc[i]), .is_terc(c_terc[i]), .terc(ct[i]),
		                 .is_vid(c_vid[i]), .d(cd[i]), .invalid(c_inv[i]));
	end endgenerate

	// stage 1: register classification
	reg [2:0] r_ctrl, r_inv, r_vid;
	reg [1:0] r_c [0:2];
	reg [3:0] r_t [0:2];
	reg [7:0] r_d [0:2];
	reg [9:0] r_s [0:2];
	reg [2:0] r_dguard;
	integer k1, k2, k3, k4;
	always @(posedge clk) begin
		r_ctrl <= c_ctrl;
		r_inv  <= c_inv & {3{en}};
		r_vid  <= c_vid;
		for (k1 = 0; k1 < 3; k1 = k1 + 1) begin
			r_c[k1] <= cc[k1];
			r_t[k1] <= ct[k1];
			r_d[k1] <= cd[k1];
			r_s[k1] <= sv[k1];
		end
		r_dguard <= {s2 == GUARD_DATA, s1 == GUARD_DATA, 1'b0};
	end

	// stage 2: period state machine
	localparam P_CTRL = 0, P_VGUARD = 1, P_VIDEO = 2, P_DLEAD = 3, P_ISL = 4, P_DTRAIL = 5;
	reg [2:0] st = P_CTRL;
	reg [3:0] pre_cnt;
	reg [3:0] pre_ctl;
	reg [1:0] pend;          // 0 none, 1 video, 2 island
	reg [23:0] hdmi_age;
	wire all_ctrl = &r_ctrl;
	wire [3:0] ctl = {r_c[2], r_c[1]};

	// Running disparity per lane during video. For a valid video symbol
	// the encoder's q_m is the received word with the inversion undone and
	// q_m[8] = s[8], so only popcount(q_m) is needed (computed in stage 1).
	reg [3:0] r_n1 [0:2];
	always @(posedge clk)
		for (k2 = 0; k2 < 3; k2 = k2 + 1)
			r_n1[k2] <= popcount8(sv[k2][9] ? ~sv[k2][7:0] : sv[k2][7:0]);
	reg signed [5:0] rd [0:2];
	reg [2:0] disp_bad;
	reg signed [5:0] rd_n [0:2];
	always @(*) begin
		for (k3 = 0; k3 < 3; k3 = k3 + 1) begin : dsp
			reg qm8, exp9;
			reg signed [5:0] diff;
			qm8 = r_s[k3][8];
			diff = $signed({2'b00, r_n1[k3], 1'b0}) - 6'sd8;
			if (rd[k3] == 0 || r_n1[k3] == 4) begin
				exp9 = ~qm8;
				rd_n[k3] = qm8 ? rd[k3] + diff : rd[k3] - diff;
			end else if ((rd[k3] > 0 && r_n1[k3] > 4) || (rd[k3] < 0 && r_n1[k3] < 4)) begin
				exp9 = 1'b1;
				rd_n[k3] = rd[k3] + $signed({4'b0, qm8, 1'b0}) - diff;
			end else begin
				exp9 = 1'b0;
				rd_n[k3] = rd[k3] - $signed({4'b0, ~qm8, 1'b0}) + diff;
			end
			disp_bad[k3] = (exp9 != r_s[k3][9]);
		end
	end

	reg isl_first;
	reg hdmi_hit = 1'b0;  // preamble seen: reload hdmi_age next clock (timing: keeps the
	                      // preamble compare off the 24-bit counter's load path)
	reg synced = 0;     // a control period has been seen since en rose
	always @(posedge clk) begin
		isl <= 1'b0;
		isl_start <= 1'b0;
		de <= 1'b0;
		err_invalid <= r_inv;
		err_disp <= 3'b000;
		hdmi_hit <= 1'b0;
		if (hdmi_hit)
			hdmi_age <= 24'hffffff;
		else if (hdmi_age != 0)
			hdmi_age <= hdmi_age - 1;
		hdmi_mode <= (hdmi_age != 0);
		if (!en) begin
			st <= P_CTRL;
			pend <= 0;
			pre_cnt <= 0;
			synced <= 0;
		end else if (!synced) begin
			synced <= all_ctrl;   // start decoding at a control period
		end else if (all_ctrl) begin
			st <= P_CTRL;
			{vsync, hsync} <= r_c[0];
			if (ctl == pre_ctl) begin
				if (pre_cnt != 4'hf)
					pre_cnt <= pre_cnt + 4'd1;
			end else
				pre_cnt <= 4'd1;
			pre_ctl <= ctl;
			if (pre_cnt >= 4'd7 && ctl == pre_ctl && ctl == 4'b0001) begin
				pend <= 1; hdmi_hit <= 1'b1;
			end else if (pre_cnt >= 4'd7 && ctl == pre_ctl && ctl == 4'b0101) begin
				pend <= 2; hdmi_hit <= 1'b1;
			end else if (ctl == 4'b0000)
				pend <= 0;
		end else begin
			case (st)
			P_CTRL: begin
				pend <= 0;
				// this character is the first of the two guard band characters
				if (pend == 1)
					st <= P_VGUARD;
				else if (pend == 2) begin
					st <= P_DLEAD;
					{vsync, hsync} <= r_t[0][1:0];
				end else
					st <= P_VIDEO;
			end
			P_VGUARD: st <= P_VIDEO;       // second guard character
			P_DLEAD: begin
				{vsync, hsync} <= r_t[0][1:0];
				st <= P_ISL;
				isl_first <= 1'b1;
			end
			P_ISL: begin
				{vsync, hsync} <= r_t[0][1:0];
				if (r_dguard[1] && r_dguard[2])
					st <= P_DTRAIL;
				else begin
					isl <= 1'b1;
					isl_start <= isl_first;
					isl_first <= 1'b0;
				end
			end
			P_DTRAIL: {vsync, hsync} <= r_t[0][1:0];
			default: ;
			endcase
		end
		// video pixel output for the character currently in stage 1
		if (en && synced && ((st == P_VIDEO && !all_ctrl) || (st == P_CTRL && !all_ctrl && pend == 0))) begin
			de  <= 1'b1;
			rgb <= {r_d[2], r_d[1], r_d[0]};
			for (k4 = 0; k4 < 3; k4 = k4 + 1) begin
				rd[k4] <= rd_n[k4];
				err_disp[k4] <= disp_bad[k4] && r_vid[k4];
			end
		end else
			for (k4 = 0; k4 < 3; k4 = k4 + 1)
				rd[k4] <= 0;
		isl_nib <= {r_t[2], r_t[1], r_t[0]};
	end
endmodule
