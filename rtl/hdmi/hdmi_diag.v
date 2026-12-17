// Drop-out diagnostics and fix mode bits (docs/phases/03-dropout-survey.md §7, F5), on
// BSCANE2 USER3 (IR 0x22), sysclk domain. Read-only taps of status levels: nothing here
// feeds the repeater path except the mode bits, which only select between reset and HPD
// sources (rx_rst_ctrl, hpd_seq.vh).
//
// Sticky counters, saturating, cleared only by a diag clear (USER3 ctrl bit 0), not by
// BTN1, --clear or an RX reset. Times in 16 us ticks (16-bit fields: up to 1.05 s,
// saturating); time stamps are seconds since configuration (mod 65536).
// Field map (also in sw/jtag/hdmi_status.py DIAG_FIELDS), LSB first, W = 320:
//     0 magic 16'hD1A6     16 version 8      24 modes 4       28 modes at configuration 4
//    32 uptime s 24        56 HPD_QUAL ms 8
//    64 sink HPD raw edges 12               76 shortest sink HPD pulse (ticks) 16 (FFFF: none)
//    92 sink HPD qualified changes 8
//   100 source HPD drops started by a sink HPD event 8   108 by BTN2/JTAG 8   116 by edid_replug 8
//   124 repeater blank events (s_valid falls) 12        136 longest blank (ticks) 16
//   152 lane unlock events (all-lanes-locked falls) 8
//   160 RX MMCM LOCKED-low events 12                     172 longest LOCKED low (ticks) 16
//   188 RX resets 8   196 TX resets 8   204 msys / IDELAYCTRL losses 8
//   212 BTN0 presses 6   218 BTN2 presses 6
//   224 last sink HPD edge (s) 16   240 last blank (s) 16   256 last LOCKED low (s) 16
//   272 last source HPD drop (s) 16 288 last RX reset (s) 16 304 txresync pulses 8
//   312 0
// LITE = 1 (DIAG = 2 in hdmi_rx_board; user 2026-12-16: only what the TV drop-out question needs, ~1/3 of the
// flip-flops: the full map's wide register bank would not fit the capture rectangle with mode A): W = 128,
// version 2. Counters yosys sees unread (timers, time stamps, buttons) are removed by synthesis.
//     0 magic 16'hD1A6     16 version 8 (2)  24 modes 4       28 modes at configuration 4
//    32 uptime s 16
//    48 TX resets 8   56 RX resets 8   64 repeater blanks 8   72 RX MMCM LOCKED lows 8
//    80 lane unlocks 8   88 sink HPD qualified changes 8   96 source HPD drops by sink HPD 8
//   104 TX clean-up clock (tx_st, TX_CLEAN): relocks 8, slips 6 (tx1 domain, read twice), tx_ok 1, PLL locked 1
//   120 0
// ctrl (the bits shifted in, latched on Update-DR): [0] clear the counters, [1] write the
// mode bits from [7:4] = {txresync, txsplit, lockf, hpdq}. A status read shifts zeros:
// no effect.
module hdmi_diag #(
	parameter integer     CLK_HZ   = 125000000,
	parameter [3:0]       MODES0   = 4'b0111,     // {txresync, txsplit, lockf, hpdq} at configuration
	parameter integer     QUAL_MS  = 99,
	parameter integer     JTAG     = 1,           // 0: no BSCANE2 (modes stay MODES0)
	parameter integer     LITE     = 0            // 1: the 128-bit map above (version 2)
) (
	input  wire       clk,            // sysclk
	output reg  [3:0] modes = MODES0,
	// sysclk-domain inputs
	input  wire       sink_hpd,       // synchronised HDMI OUT HPD pin
	input  wire       sink_q,         // qualified level (hpd_seq.vh)
	input  wire       drop_sink, drop_kick, drop_replug,   // pulses: source HPD drop started
	input  wire       lk_low,         // rx_rst_ctrl: RX MMCM LOCKED low
	input  wire       resync,         // rx_rst_ctrl: txresync pulse
	input  wire       btn0, btn2,     // pulses (synchronised edges)
	// asynchronous levels (synchronised here)
	input  wire       s_valid,        // recovered clock: deskew locked (repeater not blanking)
	input  wire       lanes_locked,   // recovered clock: &lane_locked
	input  wire       rx_rst, tx_rst, // recovered clock (asynchronous assert)
	input  wire       clk_ok,         // msys locked & IDELAYCTRL ready
	input  wire [15:0] tx_st          // LITE: {PLL locked, tx_ok, slips[5:0], relocks[7:0]} (0 without TX_CLEAN)
);
	localparam integer W = LITE ? 128 : 320;
	localparam integer TICK = CLK_HZ / 62500;      // 16 us

	// ---- time base
	reg [10:0] pre = 0;
	reg        tk = 1'b0;
	reg [15:0] sub = 0;
	reg [23:0] up_s = 0;
	always @(posedge clk) begin
		tk  <= (pre == TICK - 1);
		pre <= (pre == TICK - 1) ? 11'd0 : pre + 11'd1;
		if (tk) begin
			if (sub == 16'd62499) begin sub <= 0; up_s <= up_s + 24'd1; end
			else sub <= sub + 16'd1;
		end
	end

	// ---- synchronised levels and their edges
	wire [4:0] lv;
	sync_bits #(5) sy (.clk(clk), .d({clk_ok, tx_rst, rx_rst, lanes_locked, s_valid}), .q(lv));
	reg  [4:0] lv_d = 5'b00000;
	reg        hpd_d = 1'b0, sq_d = 1'b0, lk_d = 1'b1;
	always @(posedge clk) begin
		lv_d <= lv; hpd_d <= sink_hpd; sq_d <= sink_q; lk_d <= lk_low;
	end
	wire e_hpd    = sink_hpd != hpd_d;
	wire e_sq     = sink_q != sq_d;
	wire e_blank  = lv_d[0] & ~lv[0];
	wire e_unblk  = ~lv_d[0] & lv[0];
	wire e_lane   = lv_d[1] & ~lv[1];
	wire e_rxrst  = ~lv_d[2] & lv[2];
	wire e_txrst  = ~lv_d[3] & lv[3];
	wire e_clk    = lv_d[4] & ~lv[4];
	wire e_lk     = lk_low & ~lk_d;
	wire e_lkend  = ~lk_low & lk_d;
	wire e_drop   = drop_sink | drop_kick | drop_replug;

	// ---- JTAG (USER3) control
	wire [W-1:0] st;
	wire [7:0]   ctl;
	wire         jtog;
	generate if (JTAG) begin : j
		wire [W-1:0] c;
		xil_bscan #(.CHAIN(3), .W(W)) bs (.status(st), .ctrl(c), .ctrl_toggle(jtog));
		assign ctl = c[7:0];
	end else begin : nj
		assign ctl = 8'd0;
		assign jtog = 1'b0;
	end endgenerate
	wire jt;
	sync_bits sj (.clk(clk), .d(jtog), .q(jt));
	reg jt_d = 1'b0, clr = 1'b0;
	always @(posedge clk) begin
		jt_d <= jt;
		clr  <= (jt != jt_d) && ctl[0];
		if ((jt != jt_d) && ctl[1])
			modes <= ctl[7:4];
	end

	// ---- counters
	reg [11:0] n_hpd = 0, n_blank = 0, n_lk = 0;
	reg [7:0]  n_sq = 0, n_ds = 0, n_dk = 0, n_dr = 0, n_lane = 0, n_rx = 0, n_tx = 0, n_clk = 0, n_rs = 0;
	reg [5:0]  n_b0 = 0, n_b2 = 0;
	reg [15:0] w_hpd = 16'hffff, w_hmin = 16'hffff, w_blank = 0, w_bmax = 0, w_lk = 0, w_lmax = 0;
	reg [15:0] t_hpd = 0, t_blank = 0, t_lk = 0, t_drop = 0, t_rx = 0;
	wire [15:0] now = up_s[15:0];
	always @(posedge clk) begin
		// pulse-width timers (ticks, saturating)
		if (e_hpd)              w_hpd <= 0;
		else if (tk && ~&w_hpd) w_hpd <= w_hpd + 16'd1;
		if (e_blank)            w_blank <= 0;
		else if (tk && ~&w_blank && !lv[0]) w_blank <= w_blank + 16'd1;
		if (e_lk)               w_lk <= 0;
		else if (tk && ~&w_lk && lk_low) w_lk <= w_lk + 16'd1;
		if (clr) begin
			n_hpd <= 0; n_blank <= 0; n_lk <= 0; n_sq <= 0; n_ds <= 0; n_dk <= 0; n_dr <= 0;
			n_lane <= 0; n_rx <= 0; n_tx <= 0; n_clk <= 0; n_rs <= 0; n_b0 <= 0; n_b2 <= 0;
			w_hmin <= 16'hffff; w_bmax <= 0; w_lmax <= 0;
			t_hpd <= 0; t_blank <= 0; t_lk <= 0; t_drop <= 0; t_rx <= 0;
		end else begin
			if (e_hpd) begin
				if (~&n_hpd) n_hpd <= n_hpd + 12'd1;
				if (w_hpd < w_hmin) w_hmin <= w_hpd;      // the level that just ended
				t_hpd <= now;
			end
			if (e_sq && ~&n_sq)           n_sq <= n_sq + 8'd1;
			if (drop_sink && ~&n_ds)      n_ds <= n_ds + 8'd1;
			if (drop_kick && ~&n_dk)      n_dk <= n_dk + 8'd1;
			if (drop_replug && ~&n_dr)    n_dr <= n_dr + 8'd1;
			if (e_drop)                   t_drop <= now;
			if (e_blank) begin
				if (~&n_blank) n_blank <= n_blank + 12'd1;
				t_blank <= now;
			end
			if (e_unblk && w_blank > w_bmax) w_bmax <= w_blank;
			if (e_lane && ~&n_lane)       n_lane <= n_lane + 8'd1;
			if (e_lk) begin
				if (~&n_lk) n_lk <= n_lk + 12'd1;
				t_lk <= now;
			end
			if (e_lkend && w_lk > w_lmax) w_lmax <= w_lk;
			if (e_rxrst) begin
				if (~&n_rx) n_rx <= n_rx + 8'd1;
				t_rx <= now;
			end
			if (e_txrst && ~&n_tx)        n_tx <= n_tx + 8'd1;
			if (e_clk && ~&n_clk)         n_clk <= n_clk + 8'd1;
			if (resync && ~&n_rs)         n_rs <= n_rs + 8'd1;
			if (btn0 && ~&n_b0)           n_b0 <= n_b0 + 6'd1;
			if (btn2 && ~&n_b2)           n_b2 <= n_b2 + 6'd1;
		end
	end

	localparam [7:0] QMS = QUAL_MS;
	function [7:0] sat8; input [11:0] v; sat8 = |v[11:8] ? 8'hff : v[7:0]; endfunction
	generate if (LITE) begin : lt
		assign st = {8'd0, tx_st, n_ds, n_sq, n_lane, sat8(n_lk), sat8(n_blank), n_rx, n_tx,
		             up_s[15:0], MODES0, modes, 8'd2, 16'hD1A6};
	end else begin : full
	assign st = {8'd0, n_rs, t_rx, t_drop, t_lk, t_blank, t_hpd, n_b2, n_b0, n_clk, n_tx, n_rx,
	             w_lmax, n_lk, n_lane, w_bmax, n_blank, n_dr, n_dk, n_ds, n_sq, w_hmin, n_hpd,
	             QMS, up_s, MODES0, modes, 8'd1, 16'hD1A6};
	end endgenerate
endmodule
