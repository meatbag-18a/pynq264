// Mode A video front end, frame control (pixel clock): decides per frame whether it is
// captured, and turns the tap into a pixel stream with frame / line markers.
//
// A frame starts at the leading edge of vsync and is judged at its first active pixel:
// - mode (vid_mode, rx_mode_detect's measurement of the previous frame) supported: not
//   interlaced, 1..1920 x 1..1088; and equal to the mode at the previous frame's first
//   pixel (stable);
// - input format from the AVI InfoFrame (vid_avi, see below) supported and unchanged, the
//   output range (cfg_full) unchanged, and fe_csc holding the coefficient set for it
//   (csc_sel / csc_ready; fe_csc reloads only while `hold` is low);
// - frame-rate selection: the frame period is measured by counting the 90 kHz PTS ticks
//   between vsync edges (saturating at 4095); a period under HALVE_BELOW ticks (default 2400 = 37.5 fps: 50 and 60 fps
//   sources, and anything faster) takes every second frame, otherwise every frame;
//   cfg_every takes every frame.
// A captured frame must then deliver exactly v_active lines of exactly h_active pixels
// before the next vsync; otherwise s_abort is raised (in stream order) and the frame is
// abandoned downstream. `disc` (-> frm_flags[0]) marks the first captured frame after
// reset, a mode / format change, an abort or `disc_set` (overflow downstream).
//
// Input format (HDMI 1.4 / CEA-861): DVI or no AVI InfoFrame: RGB full range. Y = 0 RGB:
// Q = 1 limited, Q = 2 full, else limited for CE formats (VIC >= 2) and full for IT.
// Y = 1 / 2 YCbCr 4:2:2 / 4:4:4: YQ = 1 full, else limited; BT.601 if C = 1, or C = 3 with
// EC = 0, 2, 3 (xvYCC601, sYCC601, AdobeYCC601), or C = 0 and v_active <= 576; else BT.709
// (BT.2020 is not converted). Y >= 3 (4:2:0 and reserved): unsupported.
// Range override (cfg_range, fe_cfg[3:2]): 0 / 3 auto (the rules above), 1 full, 2 limited;
// it replaces the range decision of every RGB input (DVI / no InfoFrame included) and of
// YCbCr (YQ). A change of the effective format is a format change like any other.
//
// Stream: s_v with s_d (the tap pixel), s_sof on the frame's first pixel, s_eol on the
// last pixel of each line, s_lastrow on every pixel of the last line. The per-frame
// outputs (sel, is422, hdr_*) are set with the first pixel and hold for the frame.
`default_nettype none
module fe_frame #(
	parameter integer HALVE_BELOW = 2400,
	parameter integer MAX_W = 1920,
	parameter integer MAX_H = 1088,
	parameter integer BUG = 0
) (
	input  wire        clk,
	input  wire        rst,
	input  wire [27:0] tap,          // {de, hsync, vsync, hdmi, rgb[23:0]}
	input  wire [52:0] mode,         // {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total}
	input  wire [20:0] avi,          // {valid, vic[7:0], yq[1:0], q[1:0], ec[2:0], c[1:0], y[2:0]}
	input  wire [32:0] pts,          // 90 kHz PTS in this clock
	input  wire        cfg_full,     // output range full
	input  wire        cfg_every,    // encode every frame
	input  wire [1:0]  cfg_range,    // input range: 0 / 3 auto, 1 full, 2 limited
	input  wire        disc_set,     // downstream lost a frame
	output reg         s_v = 1'b0,
	output reg  [23:0] s_d,
	output reg         s_sof = 1'b0,
	output reg         s_eol = 1'b0,
	output reg         s_lastrow = 1'b0,
	output reg         s_abort = 1'b0,
	output wire [3:0]  sel_req,      // coefficient set the input format needs now
	input  wire [3:0]  csc_sel,      // set fe_csc holds
	input  wire        csc_ready,    // ... completely
	output wire        hold,         // a frame is being captured: no reload
	output reg         is422 = 1'b0,
	output reg  [32:0] hdr_pts,
	output reg  [7:0]  hdr_mbw,
	output reg  [7:0]  hdr_mbh,
	output reg  [3:0]  hdr_vpad,     // rows to add below the last line
	output reg         hdr_disc,
	output reg         hdr_ycc,
	output reg         hdr_lim,
	output reg         unsup = 1'b0  // stable but unsupported mode or format (level)
);
	wire [12:0] h_active = mode[25:13];
	wire [11:0] v_active = mode[49:38];
	wire        v_pol = mode[50];
	wire        interlaced = mode[52];

	// tap registered, and once more: the pixel in the second stage is the last of its line
	// when the first stage has no DE
	reg        de_i = 1'b0, vs_i = 1'b0, hdmi_i = 1'b0, de_d = 1'b0, vsa_d = 1'b0;
	reg [23:0] d_i, d_d;
	wire       vs_act  = vs_i ^ ~v_pol;
	wire       vs_rise = vs_act && !vsa_d;
	always @(posedge clk) begin
		de_i   <= tap[27];
		vs_i   <= tap[25];
		hdmi_i <= tap[24];
		d_i    <= tap[23:0];
		de_d   <= de_i;
		d_d    <= d_i;
		vsa_d  <= vs_act;
	end

	// format decode and the slow comparisons, registered (they settle in the blanking
	// between vsync and the first pixel)
	wire [2:0] a_y = avi[2:0];
	wire [1:0] a_c = avi[4:3];
	wire [2:0] a_ec = avi[7:5];
	wire [1:0] a_q = avi[9:8];
	wire [1:0] a_yq = avi[11:10];
	wire [7:0] a_vic = avi[19:12];
	wire       a_on = avi[20] && hdmi_i;
	reg  [2:0] f_type = 3'd0;
	reg        f_422 = 1'b0, f_unsup = 1'b0, sd = 1'b0;
	reg        m_ok = 1'b0, m_same = 1'b0, f_same = 1'b0, halve = 1'b0;
	reg  [52:0] mode_prev = 53'd0;
	reg  [4:0]  fmt_prev = 5'd0;
	reg  [11:0] pcnt = 12'd0;                   // PTS ticks since the last vsync edge
	reg         pts0_d = 1'b0;
	reg  [12:0] h_m1 = 13'd0, h_m2 = 13'd0;
	reg  [11:0] v_m1 = 12'd0;
	reg         w1 = 1'b0, w2 = 1'b0, v1 = 1'b0, v2 = 1'b0;
	// range override (quasi-static); BUG 24: not applied to YCbCr; BUG 25: 3 taken as limited
	wire        o_full = cfg_range == 2'd1;
	wire        o_lim  = cfg_range == 2'd2 || (cfg_range == 2'd3 && BUG == 25);
	wire        o_on   = o_full || o_lim;
	wire        rgb_lim = o_on ? o_lim : a_q == 2'd1 || (a_q != 2'd2 && a_vic >= 8'd2 && BUG != 18);
	wire        ycc_full = (o_on && BUG != 24) ? o_full : a_yq == 2'd1;
	wire        is601 = a_c == 2'd1 || (a_c == 2'd3 && (a_ec == 3'd0 || a_ec == 3'd2 || a_ec == 3'd3)) ||
	                    (a_c == 2'd0 && sd);
	reg         full_r = 1'b0;              // cfg_full, registered
	wire [4:0]  fmt = {full_r, f_422, f_type};
	// The frame decision `ok` is registered (ok_r, one clock before the first pixel). So
	// that it is the same decision as at the first pixel, the registers it is made from
	// (and sel_req) hold their value in the clock before the first pixel (pend): at the
	// first pixel they equal what ok_r saw. csc_sel can change then only if a reload
	// starts, which makes csc_ready low; csc_ready itself is used directly.
	reg         first = 1'b0;         // waiting for the frame's first pixel
	wire        pend = (first || vs_rise) && de_i;   // the next clock has the first pixel
	always @(posedge clk) begin
		sd <= v_active <= 12'd576;
		if (pend) begin
		end else if (!a_on) begin
			f_type <= {2'd0, o_lim}; f_422 <= 1'b0; f_unsup <= 1'b0;
		end else if (a_y == 3'd0) begin
			f_type <= {2'd0, rgb_lim}; f_422 <= 1'b0; f_unsup <= 1'b0;
		end else if (a_y > 3'd2) begin
			f_type <= 3'd0; f_422 <= 1'b0; f_unsup <= 1'b1;
		end else begin
			f_type <= {is601 ? 2'd2 : 2'd1, ycc_full};
			f_422  <= a_y == 3'd1;
			f_unsup <= 1'b0;
		end
		if (!pend) begin
			full_r <= cfg_full;
			m_ok   <= !interlaced && h_active != 0 && h_active <= MAX_W && v_active != 0 && v_active <= MAX_H;
			m_same <= mode == mode_prev;
			f_same <= fmt == fmt_prev;
		end
		pts0_d <= pts[0];
		if (vs_rise) begin
			halve <= pcnt < HALVE_BELOW;
			pcnt  <= 12'd0;
		end else if (pts[0] != pts0_d && pcnt != 12'hfff)
			pcnt <= pcnt + 12'd1;
		h_m1 <= h_active - 13'd1;
		h_m2 <= h_active - 13'd2;
		w2   <= h_active == 13'd2;
		v_m1 <= v_active - 12'd1;
		w1   <= h_active == 13'd1;
		v1   <= v_active == 12'd1;
		v2   <= v_active == 12'd2;
	end

	reg         cap = 1'b0;           // capturing
	reg         disc = 1'b1;
	reg         phase = 1'b1;
	reg         bad_d = 1'b0;
	reg  [12:0] hcnt = 13'd0, hl_m2 = 13'd0;    // index of the pixel, last index of a line - 1
	reg         hl_z = 1'b0;                    // last index of a line is 0 (1-pixel lines)
	reg         at_end = 1'b0;                  // hcnt == last index of a line (registered)
	reg  [11:0] rowp = 12'd1, vl_m1 = 12'd0;    // index of the next row, last row index
	reg         lastrow = 1'b0;                 // the current row is the last
	assign sel_req = {f_type, full_r};
	assign hold    = cap;
	reg         ok_r = 1'b0;
	always @(posedge clk)
		ok_r <= m_ok && m_same && f_same && !f_unsup && csc_sel == sel_req;
	wire        ok   = ok_r && csc_ready;
	// take (this frame is not dropped by the rate rule) registered every clock, from the
	// values the first pixel will see: halve's next value (it changes at vs_rise, which
	// can be the clock before the first pixel), phase (changes only at the first pixel)
	// and cfg_every (quasi-static). Timing: cfg_every / halve / phase are off the path
	// into capn and cap (the clk_px limiter started at cfg_every, cap_fe_top seed 2).
	// BUG 20: take_r from halve's current value (one frame late after a rate change).
	reg         take_r = 1'b1;
	wire        halve_nx = (vs_rise && BUG != 20) ? pcnt < HALVE_BELOW : halve;
	always @(posedge clk)
		take_r <= cfg_every || !halve_nx || phase || BUG == 15;
	wire        take = take_r;
	wire        go   = ok && take;
	wire        px_first = de_d && first;
	wire        px_last  = de_d && !de_i;
	wire        capn = px_first ? go : cap;
	wire        len_ok    = px_first ? w1 : at_end;               // this pixel ends a full line
	wire        lastrow_n = px_first ? v1 : lastrow;
	wire        nextlast  = px_first ? v2 : rowp == vl_m1;        // the next row is the last
	// Pixel and row position, counted on every line whether or not the frame is captured
	// (reloaded at the first pixel, read only while capturing), so neither the capture
	// decision (capn) nor rst is on their enables / resets (timing: capn -> hcnt reset
	// was the clk_px limiter, cap_fe_top seed 2 with the wide region).
	always @(posedge clk)
		if (de_d) begin
			hcnt <= px_last ? 13'd0 : px_first ? 13'd1 : hcnt + 13'd1;
			// at_end for the next pixel, from the line length this frame is captured with
			// (loaded with go at the first pixel: h_m1 / w1 / w2 then)
			at_end <= px_last ? (px_first ? w1 : hl_z) : px_first ? w2 : hcnt == hl_m2;
			if (px_first) begin
				rowp    <= 12'd1;
				lastrow <= v1;
			end
			if (px_last) begin
				rowp    <= px_first ? 12'd2 : rowp + 12'd1;
				lastrow <= nextlast;
			end
		end
	wire [12:0] w16 = h_active + 13'd15;
	wire [11:0] h16 = v_active + 12'd15;
	always @(posedge clk) begin
		s_v     <= 1'b0;
		s_sof   <= 1'b0;
		s_eol   <= 1'b0;
		s_abort <= 1'b0;
		s_d     <= d_d;
		if (rst) begin
			first <= 1'b0; cap <= 1'b0; disc <= 1'b1; phase <= 1'b1;
			mode_prev <= 53'd0; unsup <= 1'b0; bad_d <= 1'b0;
		end else begin
			if (disc_set)
				disc <= 1'b1;
			if (px_first) begin
				first     <= 1'b0;
				mode_prev <= mode;
				fmt_prev  <= fmt;
				// reported only when seen at two frames in a row (three equal modes): a
				// disturbed raster can make the mode detector repeat a wrong value once
				bad_d     <= m_same && (!m_ok || f_unsup);
				unsup     <= m_same && (!m_ok || f_unsup) && bad_d;
				phase     <= (ok && halve && !cfg_every) ? ~phase : 1'b1;
				if (!ok)
					disc <= 1'b1;
				if (go) begin
					hl_m2 <= h_m2;
					hl_z  <= w1;
					vl_m1 <= v_m1;
					is422    <= f_422;
					hdr_pts  <= BUG == 17 ? pts - 33'd1 : pts;
					hdr_mbw  <= w16[11:4];
					hdr_mbh  <= h16[11:4];
					hdr_vpad <= 4'd0 - v_active[3:0];
					hdr_disc <= disc || disc_set;
					hdr_ycc  <= f_type[2:1] != 2'd0;
					hdr_lim  <= f_type[2:1] == 2'd0 ? f_type[0] : !f_type[0];
					disc     <= 1'b0;
				end
			end
			cap <= capn;
			if (de_d && capn) begin
				s_v       <= 1'b1;
				s_sof     <= px_first;
				s_eol     <= px_last;
				s_lastrow <= lastrow_n;
				if (px_last) begin
					if (!len_ok && BUG != 16) begin      // wrong line length
						s_abort <= 1'b1;
						cap     <= 1'b0;
						disc    <= 1'b1;
					end else if (lastrow_n)
						cap <= 1'b0;                    // frame complete
				end
			end
			if (vs_rise) begin
				first <= 1'b1;
				if (cap) begin                          // vsync before the last line
					s_abort <= 1'b1;
					cap     <= 1'b0;
					disc    <= 1'b1;
				end
			end
		end
	end
endmodule
`default_nettype wire
