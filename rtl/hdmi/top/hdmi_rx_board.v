// Phase 2 / Phase 3 board design for the PYNQ-Z1, PL only (loaded over
// JTAG; the PS is not used).
//   PASSTHROUGH = 0 (Phase 2): HDMI IN is received, aligned and decoded;
//     the decoded pixels are re-encoded as DVI on HDMI OUT (visual check,
//     not bit-exact).
//   PASSTHROUGH = 1 (Phase 3): symbol-level repeater, HDMI IN -> HDMI OUT
//     bit-exact (data islands included); the decoded capture tap feeds
//     only a frame CRC / island counter for the status register.
// Status and control over JTAG (BSCANE2 USER1, 576 bits; see
// sw/jtag/hdmi_status.py for the field map), LEDs, buttons.
//   LED0 RX clock MMCM locked   LED1 all three lanes locked
//   LED2 deskew locked          LED3 on = no symbol errors in the last
//                                    second, blinking = errors
//   LD4 green: HDMI (data islands seen), LD4 blue: sysclk heartbeat,
//   LD5 red: HDMI OUT HPD pin level (raw)
//   BTN0 re-scan eyes   BTN1 clear error counters
//   BTN2 drop source HPD for 200 ms (source re-reads the EDID)
// AUDIO = 1 (Phase 4, with PASSTHROUGH): hdmi_audio on the capture tap
//   (data-island decoder, 90 kHz PTS, audio FIFO, capture RAM) with its
//   own status/readout register on BSCANE2 USER2; design code 4.
// EDID_PROXY = 1 (Phase 3 option): edid_proxy reads the monitor's EDID on
//   HDMI OUT's DDC (M17/M18), filters it to what the design supports and
//   serves it on HDMI IN (edid.hex is the fallback); status in USER1 bits
//   544-575, ctrl bit 3 = re-read. Sysclk only, outside the TMDS path.
// CAPTURE = 1 (Phase 5, with AUDIO): PS7 (FCLK0, M_AXI_GP0, S_AXI_HP0, IRQF2P[0]) and the
//   capture engine (rtl/ps7/cap_audio.v, GP0 0x43C00000; Gate A's ps7_regs at 0x40000000):
//   the audio FIFO's read side runs on FCLK0 and is written to the DDR ring
//   (docs/capture-interface.md); hdmi_audio's capture RAM is left out. Only the audio
//   FIFO's read side connects the capture tap to the PS: the repeater path is unchanged.
// CAPTURE = 2 (mode A, rtl/top/mode_a_top.v): the capture engine and the PS7 are outside
//   (rtl/ps7/ps7_mode_a.v, which needs more of the PS7 than ps7_capture has): the audio
//   FIFO's read side (cap_valid / cap_data / cap_ready, in cap_clk = FCLK0 from that
//   wrapper), the 90 kHz PTS (pts_gray) and the STATUS_GP0 words (gp0_st, cleared by a
//   toggle of gp0_st_clr) are ports. With CAPTURE = 0 or 1 those inputs are unused and
//   may be left open (cap_valid / cap_data then read 0; pts_gray and gp0_st are driven
//   whenever AUDIO / STATUS_GP0 build them).
// DEBUG = 1 (all bring-up tops): everything above. DEBUG = 0 (mode A, rtl/top/): no JTAG
//   (neither USER1 nor USER2), no frame CRC, no 32-bit error counters, no snapshots, no
//   capture statistics and no Gate A registers (ps7_capture DEBUG). The LEDs and BTN0-2
//   stay; LED3's error blink then comes from a per-clock invalid-symbol flag. The repeater,
//   audio, EDID proxy and capture engine are the same in both. docs/capture-interface.md.
// STATUS_GP0 = 1 (with CAPTURE; mode A turns it on): lock, mode and error flags as four
//   words in the capture engine's GP0 registers (0x43C00058-64; rtl/hdmi/hdmi_gp0_status.v,
//   docs/capture-interface.md), the bring-up status of a DEBUG = 0 build. Read-only taps of
//   status signals, synchronised into FCLK0; independent of DEBUG.
// MSYS_CORE = 1: msys runs at VCO 1075 MHz (125 MHz x 43 / 5): CLKOUT0 / 5.375 = 200.0 MHz
//   for the IDELAYCTRL (its only load; 200 +- 10 MHz), CLKOUT1 / 15 = 71.67 MHz on clk_core
//   (BUFG) for mode A's encoder core, so the core needs no MMCM of its own. MSYS_CORE = 0:
//   VCO 1000 MHz, / 5 = 200 MHz, clk_core = 0.
//   With TX_BUFIO = 1 msys is bank 35's PLLE2_ADV (PLLE2_ADV_X1Y2, LOC-pinned; the bank's MMCM is the
//   TX clean-up stage): VCO 1000 MHz (125 MHz x 8), CLKOUT0 / 5 = 200.0 MHz, CLKOUT1 / 14 =
//   71.43 MHz on clk_core (MSYS_CORE = 1; a PLL has no fractional divider for 71.67).
// Drop-out fixes and diagnostics (docs/phases/03-dropout-survey.md §7), in every top:
//   hpdq     a sink HPD change starts the 200 ms source drop (and an edid_proxy re-read) only
//            after HPD_QUAL (99 ms) stable (hpd_seq.vh)
//   lockf    the RX/TX resets follow rx_clock_ctrl's cls_valid, not the raw MMCM LOCKED
//   txsplit  the TX serialisers have their own reset, without the IDELAYCTRL condition
//   txresync (off) a short TX-only reset after a LOCKED glitch that lockf filtered
//   (rx_rst_ctrl.v); FIX_MODES sets them at configuration, hdmi_diag (DIAG = 1, BSCANE2 USER3,
//   also with DEBUG = 0) holds them at run time and counts the events (hdmi_status.py --diag).
// TX_CLEAN = 1 (docs/phases/data/tx-B.md): the TX clocks come from a second clock stage
//   (hdmi_tx_clk: PLLE2_ADV, BANDWIDTH LOW, in bank 35's CMT, fed by the BUFG'd raw TMDS clock)
//   instead of the RX MMCM; the repeater's symbols cross into that clock through tx_cdc (16-entry
//   elastic buffer, Gray pointers, fixed latency once centred). The TX reset then follows the
//   PLL (tx_clock_ctrl), not rx_rst_ctrl's tx_rst (txsplit / txresync have no effect on the TX).
//   DEBUG status bits 528-543: {tx_locked, tx_ok, tx_slips[5:0], tx_relocks[7:0]}.
//   TX_CLEAN = 0: the TX runs on the RX MMCM's clocks as before.
// TX_BUFIO = 1 (with TX_CLEAN = 1; docs/phases/data/tx-D.md): the clean-up stage is bank 35's MMCM
//   (MMCME2_ADV_X1Y2, BANDWIDTH TX_MMCM_BW, default LOW) and the serialisers are clocked the 7-series
//   way: x5 on a BUFIO (OSERDES CLK), x1 on a BUFR / 5 from the same MMCM output (OSERDES CLKDIV,
//   tx_cdc's read side, the OREG stage, the TX reset synchroniser). A BUFR clocks only its clock
//   region (X1Y2): all tx1 cells must be placed there. msys moves to bank 35's PLL (see MSYS_CORE).
// ps_clk: the PS's FCLK0 (CAPTURE, else 0), the capture engine's clock, for mode A's
//   register block and input-frame writer.
// vid_*: the capture tap's decoded video and the mode detector, in the recovered clock
//   (vid_clk), for mode A's colour converter; unused (pruned) in the bring-up tops.
module hdmi_rx_board #(
	parameter integer PASSTHROUGH = 0,
	parameter integer AUDIO       = 0,
	parameter integer EDID_PROXY  = 0,
	parameter integer CAPTURE     = 0,      // needs AUDIO
	parameter integer INIT_CLASS  = 0,     // RX MMCM class in the bitstream (rx_clock_ctrl)
	// RX MMCM BANDWIDTH ("OPTIMIZED", "LOW", "HIGH"), attribute and DRP table alike. Its outputs
	// also clock HDMI OUT, so it shapes both the RX sampling and the jitter the TV sees
	// (docs/phases/data/tx-A.md). HIGH programs the same loop filter as OPTIMIZED.
	parameter         MMCM_BW     = "OPTIMIZED",
	parameter integer DEBUG       = 1,     // JTAG status chains and statistics (see above)
	parameter integer MSYS_CORE   = 0,     // msys also makes clk_core (see above)
	parameter integer STATUS_GP0  = 0,     // bring-up status words on GP0 (see above)
	// source HPD sequencing (rtl/hdmi/hpd_seq.vh), sysclk cycles; defaults = the Phase 4 behaviour
	parameter integer HPD_CFG_LOW = 125000000,        // low after configuration (1 s)
	parameter integer HPD_DROP    = 25000000,         // BTN2 / sink change / replug drop (200 ms)
	parameter integer HPD_AUTOKICK = 0,               // extra drops after configuration (0 = off)
	parameter integer HPD_AUTOKICK_GAP = 500000000,   // HPD high before each extra drop (4 s)
	// drop-out fixes and diagnostics (docs/phases/03-dropout-survey.md §7): sink HPD
	// qualification time (99 ms), the fix mode bits at configuration {txresync, txsplit,
	// lockf, hpdq}, and the sticky diagnostics on BSCANE2 USER3 (hdmi_diag; also with DEBUG = 0)
	parameter integer HPD_QUAL    = 12375000,
	parameter [3:0]   FIX_MODES   = 4'b0111,
	parameter integer DIAG        = 1,      // hdmi_diag on USER3: 0 none, 1 full (320 bits), 2 lite (128 bits, TX clock status)
	parameter integer TX_CLEAN    = 0,     // TX clocks from the clean-up PLL (see above)
	parameter integer TX_BUFIO    = 0,     // with TX_CLEAN: TX clean-up MMCM + BUFIO / BUFR (see above)
	parameter         TX_MMCM_BW  = "LOW"  // TX_BUFIO: the TX MMCM's BANDWIDTH ("LOW" or "OPTIMIZED")
) (
	input  wire       sysclk,
	input  wire       hdmi_in_clk_p, hdmi_in_clk_n,
	input  wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire       hdmi_in_hpd,
	inout  wire       hdmi_in_scl,
	inout  wire       hdmi_in_sda,
	input  wire       hdmi_out_hpd,
	inout  wire       hdmi_out_scl,
	inout  wire       hdmi_out_sda,
	output wire       hdmi_out_clk_p, hdmi_out_clk_n,
	output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input  wire [3:0] btn,
	output wire [3:0] led,
	output wire [5:0] rgb,
	// mode A
	output wire        clk_core,         // MSYS_CORE: 71.67 MHz (71.43 with TX_BUFIO; BUFG), else 0
	output wire        clk_core_locked,  // msys locked
	output wire        ps_clk,           // FCLK0 (CAPTURE), else 0
	output wire        vid_clk,          // recovered pixel clock
	output wire        vid_rst,          // its reset
	output wire [27:0] vid_tap,          // {de, hsync, vsync, hdmi, rgb[23:0]}
	output wire [52:0] vid_mode,         // {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total}
	// CAPTURE = 2: the capture engine's side of the audio path and the status words
	input  wire         cap_clk,         // FCLK0 from the PS wrapper outside
	output wire         cap_valid,
	output wire [63:0]  cap_data,
	input  wire         cap_ready,
	output wire [32:0]  pts_gray,        // 90 kHz PTS, Gray code (sysclk); 0 without AUDIO
	output wire [127:0] gp0_st,          // STATUS_GP0 words (slow levels, any clock)
	input  wire         gp0_st_clr,      // CAPTURE = 2: toggles to clear the sticky flag
	// AVI InfoFrame fields (vid_clk; hdmi_audio avi_o; 0 without AUDIO): {valid, VIC[7:0],
	// YQ[1:0], Q[1:0], EC[2:0], C[1:0], Y[2:0]}
	output wire [20:0]  vid_avi
);
	// ---------------- system clock domain (125 MHz)
	wire c200_u, c200, l200;
	localparam integer MSYS_PLL = TX_CLEAN && TX_BUFIO;   // bank 35's MMCM is taken by the TX
	generate if (MSYS_CORE) begin : mcore
		wire ccore_u;
		if (MSYS_PLL) begin : p
			// PLLE2_ADV_X1Y2: VCO 1000 MHz; CLKOUT0 / 5 = 200.0 MHz, CLKOUT1 / 14 = 71.43 MHz
			xil_pll #(.CLKIN_PERIOD(8.0), .DIVCLK(1), .MULT(8), .DIV0(5), .DIV1(14), .BANDWIDTH("OPTIMIZED"))
				msys (.clkin(sysclk), .rst(1'b0), .clk0(c200_u), .clk1(ccore_u), .locked(l200),
					.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
		end else begin : m
			// VCO 1075 MHz (PFD 25 MHz); CLKOUT0 fractional / 5.375 = 200.0 MHz, CLKOUT1 / 15
			xil_mmcm #(.CLKIN_PERIOD(8.0), .DIVCLK(5), .MULT_F(43.0), .DIV0_F(5.375), .DIV1(15), .DIV2(8))
				msys (.clkin(sysclk), .rst(1'b0), .clk0(c200_u), .clk1(ccore_u), .clk2(), .locked(l200),
					.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
		end
		xil_bufg bcore (.i(ccore_u), .o(clk_core));
	end else begin : nomcore
		if (MSYS_PLL) begin : p
			xil_pll #(.CLKIN_PERIOD(8.0), .DIVCLK(1), .MULT(8), .DIV0(5), .DIV1(8), .BANDWIDTH("OPTIMIZED"))
				msys (.clkin(sysclk), .rst(1'b0), .clk0(c200_u), .clk1(), .locked(l200),
					.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
		end else begin : m
			xil_mmcm #(.CLKIN_PERIOD(8.0), .DIVCLK(1), .MULT_F(8.0), .DIV0_F(5.0), .DIV1(8), .DIV2(8))
				msys (.clkin(sysclk), .rst(1'b0), .clk0(c200_u), .clk1(), .clk2(), .locked(l200),
					.dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
		end
		assign clk_core = 1'b0;
	end endgenerate
	xil_bufg b200 (.i(c200_u), .o(c200));
	assign clk_core_locked = l200;
	wire idc_rdy;
	xil_idelayctrl idc (.refclk(c200), .rst(~l200), .rdy(idc_rdy));

	// ---------------- receive PHY + recovered clocks
	wire rx5, rx1, rx_locked;
	wire rx_rst;
	wire [2:0]  dly_ld;
	wire [14:0] dly_tap;
	wire [9:0]  raw0, raw1, raw2;
	wire        tclk_tog, tclk_buf, mmcm_rst;
	wire [6:0]  drp_addr;
	wire [15:0] drp_di, drp_do;
	wire        drp_en, drp_we, drp_rdy;
	hdmi_rx_phy #(.INIT_CLASS(INIT_CLASS), .MMCM_BW(MMCM_BW)) rxp (.clk_p(hdmi_in_clk_p), .clk_n(hdmi_in_clk_n),
		.d_p(hdmi_in_data_p), .d_n(hdmi_in_data_n), .mmcm_rst(mmcm_rst), .clk_x5(rx5), .clk_x1(rx1),
		.locked(rx_locked), .tclk_tog(tclk_tog), .tclk_buf(tclk_buf), .dclk(sysclk), .den(drp_en), .dwe(drp_we),
		.daddr(drp_addr), .di(drp_di), .dout(drp_do), .drdy(drp_rdy),
		.rst(rx_rst), .dly_ld(dly_ld), .dly_tap(dly_tap), .raw0(raw0), .raw1(raw1), .raw2(raw2));
	wire        tx_rst, lk_low, resync;
	wire [3:0]  fix_modes;          // {txresync, txsplit, lockf, hpdq}: hdmi_diag (runtime) or FIX_MODES

	// RX clock supervisor: measures the raw TMDS clock, reprograms the MMCM over the DRP for
	// its pixel-clock class (15-240 MHz), and resets it until it locks.
	wire [31:0] rx_khz;
	wire [1:0]  rx_cls;
	wire        rx_cls_valid, rx_locked_s, drp_error;
	wire [7:0]  reprograms, mmcm_relocks;
	reg  [3:0]  sys_rst_cnt = 0;
	always @(posedge sysclk) if (sys_rst_cnt != 4'hf) sys_rst_cnt <= sys_rst_cnt + 4'd1;
	// sys_rst_cnt != 4'hf as a register (set from the next count, so the same value in
	// every clock): the supervisor's reset comes from a flop, not from a decode of the
	// counter (closure plan A4: sys_rst_cnt started long reset paths in CP14)
	reg         sys_rst = 1'b1;
	always @(posedge sysclk) sys_rst <= sys_rst_cnt < 4'he;
	rx_clock_ctrl #(.INIT_CLASS(INIT_CLASS), .MMCM_BW(MMCM_BW)) clkctl (.clk(sysclk), .rst(sys_rst),
		.tclk_tog(tclk_tog), .locked_async(rx_locked), .mmcm_rst(mmcm_rst),
		.daddr(drp_addr), .di(drp_di), .dout(drp_do), .den(drp_en), .dwe(drp_we), .drdy(drp_rdy),
		.tmds_khz(rx_khz), .cls(rx_cls), .cls_valid(rx_cls_valid), .locked(rx_locked_s),
		.reprograms(reprograms), .relocks(mmcm_relocks), .drp_error(drp_error));

	// RX / TX resets (rx_rst_ctrl): with all fix modes 0 both are the old
	// reset_sync(~LOCKED | ~idc_rdy); lockf qualifies the lock by the supervisor's cls_valid,
	// txsplit keeps the TX serialisers out of IDELAYCTRL losses, txresync (off by default)
	// realigns them after a filtered LOCKED glitch.
	rx_rst_ctrl rrc (.sysclk(sysclk), .rx1(rx1), .locked_raw(rx_locked), .cls_valid(rx_cls_valid),
		.idc_rdy(idc_rdy), .lockf(fix_modes[1]), .txsplit(fix_modes[2]), .txresync(fix_modes[3]),
		.rx_rst(rx_rst), .tx_rst(tx_rst), .lk_low(lk_low), .resync(resync));

	// ---------------- JTAG control (TCK domain -> pulses)
	wire [575:0] status;
	wire [575:0] jctrl;
	wire         jtog;
	generate if (DEBUG) begin : u1
		xil_bscan #(.CHAIN(1), .W(576)) js (.status(status), .ctrl(jctrl), .ctrl_toggle(jtog));
	end else begin : nou1
		assign jctrl = 576'd0;
		assign jtog  = 1'b0;
	end endgenerate
	wire jtog_rx, jtog_sys;
	sync_bits sj1 (.clk(rx1), .d(jtog), .q(jtog_rx));
	sync_bits sj2 (.clk(sysclk), .d(jtog), .q(jtog_sys));
	reg jtog_rx_d = 0, jtog_sys_d = 0;
	wire jupd_rx  = jtog_rx != jtog_rx_d;
	wire jupd_sys = jtog_sys != jtog_sys_d;
	always @(posedge rx1) jtog_rx_d <= jtog_rx;
	always @(posedge sysclk) jtog_sys_d <= jtog_sys;

	wire [3:0] btn_rx, btn_sys;
	sync_bits #(4) sb1 (.clk(rx1), .d(btn), .q(btn_rx));
	sync_bits #(4) sb2 (.clk(sysclk), .d(btn), .q(btn_sys));
	reg [3:0] btn_rx_d = 0, btn_sys_d = 0;
	always @(posedge rx1) btn_rx_d <= btn_rx;
	always @(posedge sysclk) btn_sys_d <= btn_sys;
	// rescan / clr pulses registered once (timing: the button edge went straight into the three
	// lane aligners' and the counters' enables; cp19 P0). One rx1 clock later on a button or
	// JTAG event; nothing else changes.
	reg rescan = 1'b0, clr = 1'b0;
	always @(posedge rx1) begin
		rescan <= (btn_rx[0] & ~btn_rx_d[0]) | (jupd_rx & jctrl[0]);
		clr    <= (btn_rx[1] & ~btn_rx_d[1]) | (jupd_rx & jctrl[1]);
	end
	wire hpd_kick = (btn_sys[2] & ~btn_sys_d[2]) | (jupd_sys & jctrl[2]);
	wire edid_rescan = jupd_sys & jctrl[3];

	// ---------------- RX core (recovered clock domain)
	wire [9:0]  s0, s1, s2;
	wire        s_valid;
	wire        tap_de, tap_hs, tap_vs, tap_isl, tap_isl_start, tap_hdmi;
	wire [23:0] tap_rgb;
	wire [11:0] tap_nib;
	wire [2:0]  lane_locked;
	wire [14:0] eye_len, eye_start;
	wire [11:0] offsets;
	wire [23:0] scans;
	wire [8:0]  delays;
	wire [7:0]  relocks;
	wire [95:0] err_inv, err_disp;
	wire        err_any;
	wire [12:0] h_total, h_active;
	wire [11:0] v_total, v_active;
	wire        h_pol, v_pol, interlaced;
	wire [15:0] frames;
	// the RX core's synchronous reset from a local register (timing: the reset_sync output in
	// rx_rst_ctrl was placed far from the lane aligners, a 4.8 ns route to their resets; clk_px
	// 140.9 MHz). One clock later in both directions; the async assert still reaches the
	// ISERDES/OSERDES and the core freezes anyway while the clock is gone.
	reg core_rst = 1'b1;
	always @(posedge rx1) core_rst <= rx_rst;
	hdmi_rx_core core (.clk(rx1), .rst(core_rst), .rescan(rescan), .clr(clr), .raw0(raw0), .raw1(raw1), .raw2(raw2),
		.dly_ld(dly_ld), .dly_tap(dly_tap), .s0(s0), .s1(s1), .s2(s2), .s_valid(s_valid),
		.tap_de(tap_de), .tap_hsync(tap_hs), .tap_vsync(tap_vs), .tap_rgb(tap_rgb), .tap_isl(tap_isl),
		.tap_isl_start(tap_isl_start), .tap_isl_nib(tap_nib), .tap_hdmi(tap_hdmi),
		.lane_locked(lane_locked), .eye_len(eye_len), .eye_start(eye_start), .offsets(offsets), .scans(scans),
		.delays(delays), .relocks(relocks), .err_invalid(err_inv), .err_disp(err_disp),
		.err_any(err_any), .h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active),
		.h_pol(h_pol), .v_pol(v_pol), .interlaced(interlaced), .frames(frames));

	assign vid_clk  = rx1;
	assign vid_rst  = rx_rst;
	assign vid_tap  = {tap_de, tap_hs, tap_vs, tap_hdmi, tap_rgb};
	assign vid_mode = {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total};

	wire [31:0] crc;
	wire [15:0] islands;
	generate if (DEBUG) begin : fcg
		frame_crc fc (.clk(rx1), .de(tap_de), .rgb(tap_rgb), .vsync(tap_vs), .v_pol(v_pol),
			.isl_start(tap_isl_start), .crc(crc), .islands(islands));
	end else begin : nofc
		assign crc = 32'd0;
		assign islands = 16'd0;
	end endgenerate

	// bring-up status words for the capture engine's registers (STATUS_GP0; built at the end)
	wire         st_clr_i;       // the clear toggle: from ps7_capture, or the port (CAPTURE = 2)

	// ---------------- Phase 4 audio (capture-tap consumer, own JTAG chain)
	generate if (AUDIO) begin : aud
		wire tck, jsel, jcap, jsh, jupd, jtdi, jtdo;
		if (DEBUG) begin : u2
			xil_bscan_port #(.CHAIN(2)) jp (.tck(tck), .tdi(jtdi), .sel(jsel), .capture(jcap), .shift(jsh),
				.update(jupd), .tdo(jtdo));
		end else begin : nou2
			assign {tck, jsel, jcap, jsh, jupd, jtdi} = 6'd0;
		end
		wire        c_clk, c_valid, c_ready;
		wire [63:0] c_data;
		wire [32:0] c_pts_gray;
		hdmi_audio #(.CAPTURE_OUT(CAPTURE != 0), .DEBUG(DEBUG)) a (.clk_px(rx1), .rst_px(rx_rst), .clr_px(clr), .tap_isl(tap_isl),
			.tap_isl_start(tap_isl_start),
			.tap_isl_nib(tap_nib), .clk_sys(sysclk), .rx_khz(rx_khz), .tck(tck), .jsel(jsel), .jcapture(jcap),
			.jshift(jsh), .jupdate(jupd), .jtdi(jtdi), .jtdo(jtdo), .aud_seen(),
			.clk_rd(c_clk), .m_valid_o(c_valid), .m_data_o(c_data), .m_ready_i(c_ready), .pts_gray_o(c_pts_gray),
			.avi_o(vid_avi));
		assign pts_gray = c_pts_gray;
		if (CAPTURE == 2) begin : capx
			assign c_clk     = cap_clk;
			assign c_ready   = cap_ready;
			assign st_clr_i  = gp0_st_clr;
			assign cap_valid = c_valid;
			assign cap_data  = c_data;
		end else if (CAPTURE) begin : cap
			ps7_capture #(.DEBUG(DEBUG), .STATUS(STATUS_GP0)) pc (.aclk(c_clk), .s_valid(c_valid),
				.s_data(c_data), .s_ready(c_ready), .pts_gray(c_pts_gray), .btn(btn),
				.st(gp0_st), .st_clr(st_clr_i));
			assign cap_valid = 1'b0;
			assign cap_data  = 64'd0;
		end else begin : nocap
			assign c_clk   = 1'b0;
			assign c_ready = 1'b0;
			assign st_clr_i = 1'b0;
			assign cap_valid = 1'b0;
			assign cap_data  = 64'd0;
		end
		assign ps_clk = c_clk;
	end else begin : noaud
		assign st_clr_i = 1'b0;
		assign ps_clk = 1'b0;
		assign pts_gray = 33'd0;
		assign vid_avi = 21'd0;
		assign cap_valid = 1'b0;
		assign cap_data  = 64'd0;
	end endgenerate

	// ---------------- transmit
	wire [9:0] t0, t1, t2;
	generate if (PASSTHROUGH) begin : rep
		hdmi_repeater r (.clk(rx1), .valid(s_valid), .s0(s0), .s1(s1), .s2(s2), .q0(t0), .q1(t1), .q2(t2));
	end else begin : dvi
		// re-encode the decoded pixels as DVI (Phase 2 visual check)
		localparam [2:0] M_CTRL = 3'd0, M_VIDEO = 3'd1;
		wire [2:0] m = tap_de ? M_VIDEO : M_CTRL;
		tmds_encode #(.CHANNEL(0)) e0 (.clk(rx1), .mode(m), .d(tap_rgb[7:0]),   .c({tap_vs, tap_hs}), .terc(4'd0), .q(t0));
		tmds_encode #(.CHANNEL(1)) e1 (.clk(rx1), .mode(m), .d(tap_rgb[15:8]),  .c(2'b00), .terc(4'd0), .q(t1));
		tmds_encode #(.CHANNEL(2)) e2 (.clk(rx1), .mode(m), .d(tap_rgb[23:16]), .c(2'b00), .terc(4'd0), .q(t2));
	end endgenerate
	wire        tx5, tx1, txp_rst;     // the TX serialisers' clocks and reset
	wire [9:0]  u0, u1, u2;            // their symbols (tx1)
	wire        tx_rst_sel;            // the TX reset hdmi_diag sees
	wire [15:0] tx_st;                 // TX_CLEAN status (DEBUG bits 528-543)
	generate if (TX_CLEAN) begin : txc
		wire       tx_ok, tx_lk;
		wire [7:0] tx_relocks, tx_slips;
		hdmi_tx_clk #(.BUFIO(TX_BUFIO), .MMCM_BW(TX_MMCM_BW)) tck (.sysclk(sysclk), .sys_rst(sys_rst), .clkin(tclk_buf), .tmds_khz(rx_khz),
			.rx_valid(rx_cls_valid), .tx5(tx5), .tx1(tx1), .tx_rst(txp_rst), .tx_ok(tx_ok), .locked(tx_lk),
			.cls(), .relocks(tx_relocks), .reprograms(), .drp_error());
		tx_cdc cdc (.wclk(rx1), .wrst(rx_rst), .d({t2, t1, t0}), .rclk(tx1), .rrst(txp_rst),
			.q({u2, u1, u0}), .run(), .slips(tx_slips));
		assign tx_rst_sel = txp_rst;
		assign tx_st = {tx_lk, tx_ok, (tx_slips > 8'd63) ? 6'd63 : tx_slips[5:0], tx_relocks};
	end else begin : txr
		assign tx5 = rx5;
		assign tx1 = rx1;
		assign txp_rst = tx_rst;
		assign {u2, u1, u0} = {t2, t1, t0};
		assign tx_rst_sel = tx_rst;
		assign tx_st = 16'd0;
	end endgenerate
	hdmi_tx_phy txp (.clk_x5(tx5), .clk_x1(tx1), .rst(txp_rst), .q0(u0), .q1(u1), .q2(u2),
		.clk_p(hdmi_out_clk_p), .clk_n(hdmi_out_clk_n), .d_p(hdmi_out_data_p), .d_n(hdmi_out_data_n));

	// ---------------- EDID + HPD (system clock domain)
	wire scl_i, sda_i, sda_low;
	wire [7:0] edid_reads;
	wire [7:0] edid_addr, edid_xdata;
	wire       edid_busy, edid_xen;
	xil_iobuf_od pscl (.pad(hdmi_in_scl), .oe_low(1'b0), .i(scl_i));
	xil_iobuf_od psda (.pad(hdmi_in_sda), .oe_low(sda_low), .i(sda_i));
	edid_i2c #(.EXT(EDID_PROXY)) edid (.clk(sysclk), .scl_in(scl_i), .sda_in(sda_i), .sda_low(sda_low),
		.reads(edid_reads), .ext_en(edid_xen), .ext_data(edid_xdata), .addr(edid_addr), .busy(edid_busy));

	// Source HPD: see rtl/hdmi/hpd_seq.vh (1 s low after configuration,
	// 200 ms drops on BTN2 / JTAG / HDMI OUT HPD change / edid_replug,
	// `edid_hold` keeps it low until the proxied EDID is in place,
	// HPD_AUTOKICK automatic drops after configuration).
	wire sink_hpd;
	sync_bits sh (.clk(sysclk), .d(hdmi_out_hpd), .q(sink_hpd));
	wire edid_hold, edid_replug;
	wire hpdq_en = fix_modes[0];
	`include "hpd_seq.vh"
	assign hdmi_in_hpd = hpd_out;

	// EDID proxy (HDMI OUT DDC master; sysclk only)
	wire        edid_changed;
	wire [31:0] edid_status;
	wire        oscl_i, osda_i, oscl_low, osda_low;
	xil_iobuf_od poscl (.pad(hdmi_out_scl), .oe_low(oscl_low), .i(oscl_i));
	xil_iobuf_od posda (.pad(hdmi_out_sda), .oe_low(osda_low), .i(osda_i));
	generate if (EDID_PROXY) begin : ep
		// hpdq: the proxy sees the qualified sink HPD level (sink_q, hpd_seq.vh)
		edid_proxy px (.clk(sysclk), .rst(sys_rst), .sink_hpd(hpdq_en ? sink_q : sink_hpd), .rescan(edid_rescan),
			.src_hpd(hpd_out), .i2c_addr(edid_addr), .i2c_busy(edid_busy), .ext_en(edid_xen),
			.ext_data(edid_xdata), .scl_in(oscl_i), .sda_in(osda_i), .scl_low(oscl_low), .sda_low(osda_low),
			.hold(edid_hold), .replug(edid_replug), .changed(edid_changed), .status(edid_status));
	end else begin : noep
		assign {edid_xen, edid_xdata, oscl_low, osda_low, edid_hold, edid_replug, edid_changed} = 0;
		assign edid_status = 32'd0;
	end endgenerate

	// ---------------- drop-out diagnostics and fix modes (BSCANE2 USER3; sysclk)
	generate if (DIAG) begin : dg
		hdmi_diag #(.MODES0(FIX_MODES), .QUAL_MS((HPD_QUAL + 62500) / 125000), .LITE(DIAG == 2)) dgn (.clk(sysclk),
			.modes(fix_modes), .sink_hpd(sink_hpd), .sink_q(sink_q), .drop_sink(hpd_sink_ev),
			.drop_kick(hpd_kick), .drop_replug(edid_replug), .lk_low(lk_low), .resync(resync),
			.btn0(btn_sys[0] & ~btn_sys_d[0]), .btn2(btn_sys[2] & ~btn_sys_d[2]),
			.s_valid(s_valid), .lanes_locked(&lane_locked), .rx_rst(rx_rst), .tx_rst(tx_rst_sel),
			.clk_ok(l200 & idc_rdy), .tx_st(tx_st));
	end else begin : nodg
		assign fix_modes = FIX_MODES;
	end endgenerate

	// ---------------- status register (576 bits, LSB first; field map in
	// sw/jtag/hdmi_status.py; DEBUG only: unused and pruned otherwise). Multi-bit values from the recovered clock
	// domain are copied into a snapshot every 2^20 clocks; JTAG captures
	// asynchronously, so the reader reads twice and compares. Single-bit
	// flags and the system-clock fields are live.
	reg [511:0] snap = 0;
	reg [19:0]  scnt = 0;
	// snapshot enable registered (timing: the scnt == 0 decode drove the ~400-flop CE net
	// directly, clk_px's worst path in the drop-out-fix build, 141.5 MHz); one clock later
	reg         snap_go = 1'b0;
	always @(posedge rx1) begin
		scnt <= scnt + 20'd1;
		snap_go <= (scnt == 20'hfffff);
		if (snap_go)
			snap <= {crc, islands, frames, 4'd0, v_active, 4'd0, v_total, 3'd0, h_active, 3'd0, h_total,
			         err_disp, err_inv, relocks, 7'd0, delays, scans, 4'd0, offsets, 1'd0, eye_start,
			         1'd0, eye_len, 96'd0};
	end
	wire [7:0] flags = {interlaced, hpd_out, sink_hpd, tap_hdmi, s_valid, idc_rdy, rx_locked, rx_cls_valid};
	// bits 53-55: {drp_error, rx clock class[1:0]}; 512-543: RX clock supervisor counters.
	// bits 544-575: edid_proxy status (0 without EDID_PROXY)
	assign status = {edid_status, tx_st, mmcm_relocks, reprograms,
	                 snap[511:96], rx_khz, edid_reads,
	                 drp_error, rx_cls, h_pol, v_pol, lane_locked, flags,
	                 AUDIO ? 8'd4 : PASSTHROUGH ? 8'd3 : 8'd2, 32'h48444D49};

	// ---------------- LEDs
	reg [27:0] hb = 0;
	always @(posedge sysclk) hb <= hb + 28'd1;
	reg [27:0] errwin = 0;
	reg err_seen = 0, err_last = 0;
	wire any_err = (err_inv != 0) || (err_disp != 0);
	reg [95:0] e_prev = 0;
	always @(posedge rx1) begin
		errwin <= errwin + 28'd1;
		// DEBUG: a counter changed; else the per-clock flag (the counters are not built then)
		if (DEBUG ? (err_inv[31:0] != e_prev[31:0] || err_inv[63:32] != e_prev[63:32] ||
		             err_inv[95:64] != e_prev[95:64]) : err_any)
			err_seen <= 1'b1;
		e_prev <= err_inv;
		if (errwin == 28'd148500000) begin
			errwin   <= 0;
			err_last <= err_seen;
			err_seen <= 1'b0;
		end
	end
	// ---------------- bring-up status words (STATUS_GP0)
	generate if (STATUS_GP0) begin : gst
		hdmi_gp0_status gs (.clk_px(rx1), .rst_px(rx_rst), .clr_px(clr), .clr_tog(st_clr_i),
			.err_any(err_any), .err_last(err_last), .flags(flags), .lane_locked(lane_locked),
			.v_pol(v_pol), .h_pol(h_pol), .rx_cls(rx_cls), .drp_error(drp_error), .core_locked(l200),
			.h_active(h_active), .h_total(h_total), .v_active(v_active), .v_total(v_total),
			.rx_khz(rx_khz[17:0]), .st(gp0_st));
	end else begin : nogst
		assign gp0_st = 128'd0;
	end endgenerate

	wire pwm = (hb[3:0] == 4'd0);
	assign led = {err_last ? hb[23] : (rx_locked & s_valid), s_valid, &lane_locked, rx_locked};
	assign rgb = {sink_hpd & pwm, 1'b0, 1'b0, 1'b0, tap_hdmi & pwm, hb[26] & pwm};
endmodule
