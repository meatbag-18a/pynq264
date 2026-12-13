// Phase 4 audio capture subsystem, a consumer of the repeater's capture tap
// (nothing flows back into the passthrough path):
//   pixel clock: hdmi_island_dec -> aud_fifo write side (blocks + PTS)
//   sysclk:      pts90k (90 kHz PTS, Gray -> pts_sync -> pixel domain),
//                aud_fifo read side -> aud_capture (D3 capture RAM)
//   TCK:         aud_jtag (status register + capture RAM readout) on
//                BSCANE2 USER2 (raw TAP signals from xil_bscan_port)
// Clock crossings: PTS by Gray code (pts_sync); TMDS kHz sysclk -> pixel by
// cdc_hold; FIFO by Gray pointers; JTAG ctrl by a toggle (sync_bits) with
// ctrl stable until the next Update-DR; status by snapshots taken in each
// domain on a SNAP command, so the next scan reads registers that are not
// changing (no torn values; each domain's snapshot carries a sequence
// number). Field map of `status`: sw/jtag/hdmi_status.py (AUDIO_FIELDS).
//
// ctrl (last 32 bits of a USER2 scan): [0] snapshot, [1] clear counters,
// [2] arm capture, [3] with [2]: start at once, not at a block header,
// [4] FIFO hold on (stop draining), [5] hold off, [6] flush FIFO,
// [31:16] capture RAM word address for the next scan's readout.
//
// CAPTURE_OUT = 1 (Phase 5 capture top): the FIFO's read side is exported instead of
// feeding aud_capture: clock `clk_rd` (FCLK0), stream m_valid_o/m_data_o/m_ready_i to the
// capture engine (rtl/ps7/cap_audio.v). No capture RAM then (capture state/count/drained
// read 0, ctrl bits 2-6 do nothing, the read-side FIFO level in the status reads 0).
//
// DEBUG = 0 (mode A; only with CAPTURE_OUT = 1): no aud_jtag and no snapshots, so nothing
// of the status register is built; ctrl reads as 0 (BTN1's clr_px still clears). The
// decoder logic that only fed the status (channel status, InfoFrame copies, packet
// counters, the pixel-domain PTS) is then unused and pruned by synthesis.
module hdmi_audio #(
	parameter integer CAP_AW    = 14,     // 16384 x 64 bit capture = 32 RAMB36
	parameter integer FIFO_AW   = 10,
	parameter integer HOLD_LOG2 = 16,
	parameter integer PTS_INC   = 9,      // 90 kHz from 125 MHz
	parameter integer PTS_MOD   = 12500,
	parameter [32:0]  PTS_INIT  = 33'd0,
	parameter integer W         = 1536,
	parameter integer CAPTURE_OUT = 0,
	parameter integer DEBUG       = 1
) (
	// recovered pixel clock domain
	input  wire        clk_px,
	input  wire        rst_px,
	input  wire        clr_px,           // clear counters (with the RX core's)
	input  wire        tap_isl,
	input  wire        tap_isl_start,
	input  wire [11:0] tap_isl_nib,
	// system clock domain
	input  wire        clk_sys,
	input  wire [31:0] rx_khz,           // rx_clock_ctrl.tmds_khz
	// JTAG (BSCANE2 USER2)
	input  wire        tck,
	input  wire        jsel,
	input  wire        jcapture,
	input  wire        jshift,
	input  wire        jupdate,
	input  wire        jtdi,
	output wire        jtdo,
	output wire        aud_seen,         // pixel domain: a sample in the last ~0.1 s (LED)
	// CAPTURE_OUT = 1: the audio FIFO's read side (any clock)
	input  wire        clk_rd,
	output wire        m_valid_o,
	output wire [63:0] m_data_o,
	input  wire        m_ready_i,
	output wire [32:0] pts_gray_o,       // sysclk 90 kHz PTS, Gray code (pts_sync it elsewhere)
	// AVI InfoFrame fields for mode A's colour converter (clk_px; read-only tap of the
	// parser's registers): {avi_valid, VIC (PB4), YQ (PB5[7:6]), Q (PB3[3:2]),
	// EC (PB3[6:4]), C (PB2[7:6]), Y (PB1[7:5])}
	output wire [20:0] avi_o
);
	// ---------------- JTAG ctrl -> pulses in both domains
	wire [31:0] ctrl;
	wire        ctog;
	wire        ctog_px, ctog_sys;
	sync_bits sc1 (.clk(clk_px), .d(ctog), .q(ctog_px));
	sync_bits sc2 (.clk(clk_sys), .d(ctog), .q(ctog_sys));
	reg ctog_px_d = 1'b0, ctog_sys_d = 1'b0;
	always @(posedge clk_px)  ctog_px_d  <= ctog_px;
	always @(posedge clk_sys) ctog_sys_d <= ctog_sys;
	wire upd_px  = ctog_px != ctog_px_d;
	wire upd_sys = ctog_sys != ctog_sys_d;
	// registered command pulses (the snapshot enables fan out to ~1500 flops)
	reg  snap_px = 1'b0, snap_sys = 1'b0, clr_cmd_px = 1'b0, clr_sys = 1'b0;
	always @(posedge clk_px) begin
		snap_px    <= upd_px & ctrl[0];
		clr_cmd_px <= upd_px & ctrl[1];
	end
	always @(posedge clk_sys) begin
		snap_sys <= upd_sys & ctrl[0];
		clr_sys  <= upd_sys & ctrl[1];
	end
	reg  clr_dec = 1'b0;                    // registered: fans out to every counter
	always @(posedge clk_px)
		clr_dec <= clr_px | clr_cmd_px;

	// two register stages on the tap inputs: the decoder adds no load or logic
	// to hdmi_rx_core's tap nets beyond one flop each, and the placer can carry
	// the stream across the die without stretching the RX core
	(* keep *) reg        isl_1 = 1'b0, isl_start_1 = 1'b0, isl_2 = 1'b0, isl_start_2 = 1'b0;
	(* keep *) reg [11:0] nib_1 = 12'd0, nib_2 = 12'd0;
	always @(posedge clk_px) begin
		isl_1 <= tap_isl;  isl_start_1 <= tap_isl_start;  nib_1 <= tap_isl_nib;
		isl_2 <= isl_1;    isl_start_2 <= isl_start_1;    nib_2 <= nib_1;
	end

	// ---------------- PTS and TMDS clock
	wire [32:0] pts_sys, pts_gray, pts_px;
	pts90k #(.INC(PTS_INC), .MOD(PTS_MOD), .INIT(PTS_INIT)) ptsc (.clk(clk_sys), .pts(pts_sys), .pts_gray(pts_gray), .tick());
	pts_sync ptss (.clk(clk_px), .gray(pts_gray), .pts(pts_px));
	assign pts_gray_o = pts_gray;
	wire         avi_valid;
	wire [223:0] avi_pb;
	assign avi_o = {avi_valid, avi_pb[39:32], avi_pb[47:46], avi_pb[27:26], avi_pb[30:28], avi_pb[23:22],
		avi_pb[15:13]};
	wire [19:0] khz_sys = (rx_khz > 32'hfffff) ? 20'hfffff : rx_khz[19:0];
	wire [19:0] khz_px;
	cdc_hold #(.W(20), .PER_LOG2(HOLD_LOG2)) khz (.aclk(clk_sys), .d(khz_sys), .bclk(clk_px), .q(khz_px));

	// ---------------- decoder (pixel clock)
	wire         aud_valid, cs_valid, acr_valid, aif_valid;
	wire [23:0]  aud_l, aud_r, avi_hdr, aif_hdr;
	wire [10:0]  aud_flags;
	wire [191:0] cs_l, cs_r;
	wire [19:0]  acr_n, acr_cts, fs_hz;
	wire [2:0]   fs_code;
	wire [223:0] aif_pb;
	wire [7:0]   other_type;
	wire [15:0]  c_pkt, c_frm, c_nomark, c_hc, c_hb, c_sc, c_sb, c_perr, c_blk, c_l1, c_acr, c_acrb, c_avi, c_avib,
	             c_aif, c_aifb, c_null, c_oth;
	wire [31:0]  c_smp;
	// the decoder takes the RX reset one clock late from a local register
	// (timing: the reset_sync output spans the whole recovered-clock domain;
	// aud_cdc keeps rst_px itself, it must see the reset while the clock is
	// stopped)
	reg rst_dec = 1'b1;
	always @(posedge clk_px) rst_dec <= rst_px;
	hdmi_island_dec dec (.clk(clk_px), .rst(rst_dec), .clr(clr_dec), .isl(isl_2), .isl_start(isl_start_2),
		.isl_nib(nib_2), .ref_khz(khz_px),
		.aud_valid(aud_valid), .aud_l(aud_l), .aud_r(aud_r), .aud_flags(aud_flags), .cs_l(cs_l), .cs_r(cs_r),
		.cs_valid(cs_valid), .acr_n(acr_n), .acr_cts(acr_cts), .acr_valid(acr_valid), .fs_hz(fs_hz),
		.fs_code(fs_code), .avi_hdr(avi_hdr), .avi_pb(avi_pb), .avi_valid(avi_valid), .aif_hdr(aif_hdr),
		.aif_pb(aif_pb), .aif_valid(aif_valid), .other_type(other_type), .cnt_pkt(c_pkt), .cnt_frm(c_frm),
		.cnt_nomark(c_nomark),
		.cnt_hdr_corr(c_hc), .cnt_hdr_bad(c_hb), .cnt_sub_corr(c_sc), .cnt_sub_bad(c_sb), .cnt_smp(c_smp),
		.cnt_perr(c_perr), .cnt_blk_err(c_blk), .cnt_aud_l1(c_l1), .cnt_acr(c_acr), .cnt_acr_bad(c_acrb),
		.cnt_avi(c_avi), .cnt_avi_bad(c_avib), .cnt_aif(c_aif), .cnt_aif_bad(c_aifb), .cnt_null(c_null),
		.cnt_other(c_oth));

	reg [23:0] act = 24'd0;
	always @(posedge clk_px)
		act <= aud_valid ? 24'hffffff : (act != 0) ? act - 24'd1 : 24'd0;
	assign aud_seen = act != 0;

	// RX resets seen (mode changes, lock loss): the decoder counters keep
	// counting across them, this tells how many happened since the last clear
	reg       rst_d = 1'b1;
	reg [7:0] c_rst = 8'd0;
	always @(posedge clk_px) begin
		rst_d <= rst_dec;
		if (clr_dec)
			c_rst <= 8'd0;
		else if (rst_dec && !rst_d && c_rst != 8'hff)
			c_rst <= c_rst + 8'd1;
	end

	// ---------------- FIFO and capture
	wire [31:0]        f_ovf, f_blocks;
	wire [FIFO_AW:0]   f_wlevel, f_wmax, f_rlevel;
	wire               m_valid, m_ready;
	wire [63:0]        m_data;
	// samples into sysclk right after the decoder: only the decoder stays in the
	// pixel domain, the block building runs at 125 MHz with the native PTS
	wire        c_valid;
	wire [62:0] c_data;
	wire [11:0] c_ovf, c_skip;
	// either clear command, in sysclk (the pixel-domain pulse crosses as a toggle)
	reg  clr_tog = 1'b0, clr_tog_d = 1'b0, clr_fifo = 1'b0;
	wire clr_tog_s;
	always @(posedge clk_px) if (clr_dec) clr_tog <= ~clr_tog;
	sync_bits scp (.clk(clk_sys), .d(clr_tog), .q(clr_tog_s));
	always @(posedge clk_sys) begin
		clr_tog_d <= clr_tog_s;
		clr_fifo  <= clr_sys | (clr_tog_s != clr_tog_d);
	end
	// (the decoder, reset with rst_px, emits no sample for > 40 clocks after
	// the reset ends, while aud_cdc's reader still sees the reset 2-3 sysclk)
	aud_cdc xs (.wclk(clk_px), .wrst(rst_px), .wclr(clr_dec), .s_valid(aud_valid), .s_l(aud_l), .s_r(aud_r),
		.s_flags(aud_flags), .fs_code(fs_code), .ovf(c_ovf), .rclk(clk_sys), .rclr(clr_fifo),
		.m_valid(c_valid), .m_data(c_data), .skip(c_skip));
	aud_fifo #(.AW(FIFO_AW)) fifo (.wclk(clk_sys), .wrst(1'b0), .wclr(clr_fifo),
		.s_valid(c_valid), .s_l(c_data[23:0]), .s_r(c_data[47:24]), .s_flags(c_data[58:48]),
		.fs_code(c_data[61:59]), .s_brk(c_data[62]), .pts(pts_sys),
		.ovf(f_ovf), .blocks(f_blocks), .wlevel(f_wlevel), .wmax(f_wmax),
		.rclk(CAPTURE_OUT ? clk_rd : clk_sys), .rflush(CAPTURE_OUT ? 1'b0 : upd_sys & ctrl[6]),
		.m_valid(m_valid), .m_data(m_data), .m_ready(m_ready), .rlevel(f_rlevel));

	wire [1:0]        cap_state;
	wire [CAP_AW:0]   cap_count;
	wire              hold;
	wire [31:0]       drained;
	wire [CAP_AW-1:0] mem_addr;
	wire [63:0]       mem_q;
	generate if (CAPTURE_OUT) begin : out
		assign m_valid_o = m_valid;
		assign m_data_o  = m_data;
		assign m_ready   = m_ready_i;
		assign cap_state = 2'd0;
		assign cap_count = 0;
		assign hold      = 1'b0;
		assign drained   = 32'd0;
		assign mem_q     = 64'd0;
	end else begin : capram
		assign m_valid_o = 1'b0;
		assign m_data_o  = 64'd0;
		aud_capture #(.CAP_AW(CAP_AW)) cap (.clk(clk_sys), .arm(upd_sys & ctrl[2]), .imm(ctrl[3]),
			.hold_on(upd_sys & ctrl[4]), .hold_off(upd_sys & ctrl[5]), .clr(clr_sys),
			.s_valid(m_valid), .s_data(m_data), .s_ready(m_ready), .state(cap_state), .count(cap_count),
			.hold(hold), .drained(drained), .rclk(tck), .raddr(mem_addr), .rdata(mem_q));
	end endgenerate

	// ---------------- snapshots and the JTAG register (DEBUG)
	generate if (DEBUG) begin : dbg
	localparam integer PX0 = 224;            // first bit of the pixel-domain snapshot
	reg [PX0-1:0] snap_s = 0;
	reg [95:0]    snap_f = 0;                // bits 384-479: FIFO statistics (sysclk)
	reg [W-1:PX0] snap_p = 0;
	reg [7:0]     seq_s = 8'd0, seq_p = 8'd0;
	wire [PX0-1:0] st_s;
	wire [W-1:0]  st_p;                // live values; only the snapshots reach JTAG

	assign st_s[31:0]    = 32'h41554434;     // "AUD4"
	assign st_s[39:32]   = 8'd2;             // field map version
	assign st_s[47:40]   = CAP_AW;
	assign st_s[55:48]   = seq_s + 8'd1;
	assign st_s[63:56]   = 8'd0;             // (seq_p, filled below)
	assign st_s[96:64]   = pts_sys;
	assign st_s[103:97]  = 7'd0;
	assign st_s[123:104] = khz_sys;
	assign st_s[127:124] = 4'd0;
	assign st_s[129:128] = cap_state;
	assign st_s[130]     = hold;
	assign st_s[135:131] = 5'd0;
	assign st_s[159:136] = cap_count;        // zero-extended
	assign st_s[191:160] = drained;
	assign st_s[207:192] = CAPTURE_OUT ? 16'd0 : f_rlevel;   // (read side in clk_rd then)
	assign st_s[219:208] = c_skip;           // aud_cdc entries skipped at RX resets
	assign st_s[PX0-1:220] = 0;

	assign st_p[PX0-1:0]   = 0;
	assign st_p[243:224]   = fs_hz;
	assign st_p[246:244]   = fs_code;
	assign st_p[250:247]   = {aif_valid, avi_valid, acr_valid, cs_valid};
	assign st_p[255:251]   = 5'd0;
	assign st_p[275:256]   = acr_n;
	assign st_p[287:276]   = c_ovf;          // pixel -> sysclk sample FIFO drops (full: a fault)
	assign st_p[319:288]   = acr_cts;
	assign st_p[352:320]   = pts_px;
	assign st_p[359:353]   = 7'd0;
	assign st_p[383:360]   = khz_px;
	assign st_p[479:384]   = 0;              // FIFO statistics: sysclk snapshot (snap_f)
	assign st_p[751:480]   = {c_oth, c_null, c_aifb, c_aif, c_avib, c_avi, c_acrb, c_acr, c_l1, c_blk, c_perr,
	                          c_sb, c_sc, c_hb, c_hc, c_frm, c_pkt};
	assign st_p[783:752]   = c_smp;
	assign st_p[791:784]   = other_type;
	assign st_p[799:792]   = c_rst;          // RX resets since the last clear
	assign st_p[831:800]   = aud_l;
	assign st_p[863:832]   = aud_r;
	assign st_p[879:864]   = aud_flags;
	assign st_p[895:880]   = c_nomark;       // packets continuing an island without a marker (info)
	assign st_p[927:896]   = avi_hdr;
	assign st_p[1151:928]  = avi_pb;
	assign st_p[1183:1152] = aif_hdr;
	assign st_p[1407:1184] = aif_pb;
	assign st_p[1471:1408] = cs_l[63:0];
	assign st_p[1535:1472] = cs_r[63:0];

	always @(posedge clk_sys)
		if (snap_sys) begin
			snap_s <= st_s;
			snap_f <= {{(15 - FIFO_AW){1'b0}}, f_wmax, {(15 - FIFO_AW){1'b0}}, f_wlevel, f_blocks, f_ovf};
			seq_s  <= seq_s + 8'd1;
		end
	// the pixel snapshot is ~1300 flops: one enable copy per 64-bit group
	localparam integer NG = (W - PX0 + 63) / 64;
	wire [NG-1:0] snap_en;
	xil_ff_rep #(.N(NG)) snrep (.clk(clk_px), .d(upd_px & ctrl[0]), .q(snap_en));
	genvar sg;
	for (sg = 0; sg < NG; sg = sg + 1) begin : sng
		localparam integer LO = PX0 + 64 * sg;
		localparam integer HI = (LO + 63 < W - 1) ? LO + 63 : W - 1;
		always @(posedge clk_px)
			if (snap_en[sg])
				snap_p[HI:LO] <= st_p[HI:LO];
	end
	always @(posedge clk_px)
		if (snap_px)
			seq_p <= seq_p + 8'd1;
	wire [W-1:0] status = {snap_p[W-1:480], snap_f, snap_p[383:PX0], snap_s[PX0-1:64], seq_p, snap_s[55:0]};

	aud_jtag #(.W(W), .CAP_AW(CAP_AW)) jt (.tck(tck), .sel(jsel), .capture(jcapture), .shift(jshift),
		.update(jupdate), .tdi(jtdi), .tdo(jtdo), .status(status), .ctrl(ctrl), .ctrl_toggle(ctog),
		.mem_addr(mem_addr), .mem_q(mem_q));
	end else begin : nodbg
		assign jtdo     = 1'b0;
		assign ctrl     = 32'd0;
		assign ctog     = 1'b0;
		assign mem_addr = {CAP_AW{1'b0}};
	end endgenerate
endmodule
