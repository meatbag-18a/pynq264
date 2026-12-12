// Mode A draft top, for area only (closure plan step 4; rtl/top/area.sh): not a functional
// design and not the final integration.
//  - hdmi_capture_top's hdmi_rx_board (passthrough repeater, audio, EDID proxy, PS7 capture
//    engine) with DEBUG = 0: no JTAG status chains, frame CRC, error counters, capture
//    statistics or Gate A registers (docs/phases/07-capture-area.md, "Implemented").
//  - Its video tap and mode detector registered into a kept sink, a stand-in for mode A's
//    colour converter (so their logic is counted, not pruned).
//  - Plus the mode A core h264_core, driven like rtl/h264/eval/h264_core_timing_top.v
//    (LFSR inputs, every output registered and XOR-reduced to two pins, so nothing is
//    optimised away), on clk_core: hdmi_rx_board's msys with MSYS_CORE = 1 (VCO 1075 MHz,
//    200.0 MHz for the IDELAYCTRL on CLKOUT0, 125 * 43 / 5 / 15 = 71.67 MHz on CLKOUT1), with
//    a reset synchroniser on its lock; no MMCM of its own. The passthrough path does not
//    see any of it: the core's only outputs are two PMOD JA pins.
module mode_a_draft_top (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb,
	output wire [1:0] ja	// XOR of every core output (PMOD JA1, JA2)
);
	wire cclk, clocked, vclk;
	wire [27:0] vtap;
	wire [52:0] vmode;
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(1), .DEBUG(0), .MSYS_CORE(1)) b (
		.sysclk(sysclk), .hdmi_in_clk_p(hdmi_in_clk_p), .hdmi_in_clk_n(hdmi_in_clk_n),
		.hdmi_in_data_p(hdmi_in_data_p), .hdmi_in_data_n(hdmi_in_data_n), .hdmi_in_hpd(hdmi_in_hpd),
		.hdmi_in_scl(hdmi_in_scl), .hdmi_in_sda(hdmi_in_sda), .hdmi_out_hpd(hdmi_out_hpd),
		.hdmi_out_scl(hdmi_out_scl), .hdmi_out_sda(hdmi_out_sda), .hdmi_out_clk_p(hdmi_out_clk_p),
		.hdmi_out_clk_n(hdmi_out_clk_n), .hdmi_out_data_p(hdmi_out_data_p), .hdmi_out_data_n(hdmi_out_data_n),
		.btn(btn), .led(led), .rgb(rgb), .clk_core(cclk), .clk_core_locked(clocked),
		.vid_clk(vclk), .vid_rst(), .vid_tap(vtap), .vid_mode(vmode));

	// stand-in for the colour converter: keeps the video tap and the mode detector
	(* keep *) reg [27:0] vtap_sink = 28'd0;
	(* keep *) reg [52:0] vmode_sink = 53'd0;
	always @(posedge vclk) begin
		vtap_sink  <= vtap;
		vmode_sink <= vmode;
	end

	wire crst;
	reset_sync rcore (.clk(cclk), .arst(~clocked), .rst(crst));

	mode_a_draft_core h (.clk(cclk), .rst(crst), .out(ja));
endmodule

// h264_core with the input and output harness of h264_core_timing_top.v, plus a reset.
module mode_a_draft_core (
	input  wire       clk,
	input  wire       rst,
	output reg  [1:0] out
);
	// four 64-bit LFSRs (as in h264_core_timing_top.v: no initial values; all-zero loads the seed)
	reg [63:0] a, b, c, d;
	always @(posedge clk) begin
		a <= ~|a ? 64'h0000_0000_0000_0001 : {a[62:0], a[63] ^ a[62] ^ a[60] ^ a[59]};
		b <= ~|b ? 64'h0123_4567_89ab_cdef : {b[62:0], b[63] ^ b[62] ^ b[60] ^ b[59]};
		c <= ~|c ? 64'hdead_beef_0bad_f00d : {c[0], c[63:1]} ^ (c[0] ? 64'hd800_0000_0000_0000 : 64'h0);
		d <= ~|d ? 64'h5a5a_a5a5_3c3c_c3c3 : {d[0], d[63:1]} ^ (d[0] ? 64'hd800_0000_0000_0000 : 64'h0);
	end
	wire [255:0] r = {d, c, b, a};
	reg rst_r, start_r;
	always @(posedge clk) begin
		rst_r <= rst | (&r[7:0]);
		start_r <= &r[11:8];
	end

	wire        busy, done, st_dropped, err_framing, err_watchdog, err_overflow, err_unsupported;
	wire [31:0] st_bits, st_cycles;
	wire [15:0] st_mb_count, st_skip_count, st_intra_count;
	wire [23:0] st_max_mb_cycles;
	wire        pix_ready, nal_valid, nal_last, rd_req_valid, rd_ready, wr_req_valid, wr_valid, wr_last;
	wire [31:0] nal_data, rd_req_addr, wr_req_addr, sim_n_err;
	wire [3:0]  nal_keep;
	wire [5:0]  rd_req_len, wr_req_len;
	wire [63:0] wr_data;
	wire        rec_valid;
	wire [127:0] rec_data;
	wire [4:0]  rec_blk;
	wire [6:0]  rec_mbx, rec_mby;

	h264_core core (
		.clk(clk),
		.rst(rst_r),
		.start(start_r),
		.busy(busy), .done(done),
		.mb_width(r[18:12]), .mb_height(r[25:19]), .qp(r[31:26]),
		.slice_type(r[32]), .idr(r[33]), .frame_num(r[37:34]), .idr_pic_id(r[53:38]),
		.wd_limit(r[77:54]), .ref_base(r[109:78]), .rec_base(r[141:110]),
		.st_bits(st_bits), .st_mb_count(st_mb_count), .st_skip_count(st_skip_count),
		.st_intra_count(st_intra_count), .st_cycles(st_cycles), .st_max_mb_cycles(st_max_mb_cycles),
		.st_dropped(st_dropped), .err_framing(err_framing), .err_watchdog(err_watchdog),
		.err_overflow(err_overflow), .err_unsupported(err_unsupported),
		.pix_valid(r[142]), .pix_ready(pix_ready), .pix_data(r[174:143]),
		.pix_sof(&r[178:175]), .pix_eol(&r[181:179]),
		.nal_valid(nal_valid), .nal_ready(r[182]), .nal_data(nal_data), .nal_keep(nal_keep),
		.nal_last(nal_last),
		.rd_req_valid(rd_req_valid), .rd_req_ready(r[183]), .rd_req_addr(rd_req_addr),
		.rd_req_len(rd_req_len), .rd_valid(r[184]), .rd_ready(rd_ready), .rd_data(r[248:185]),
		.rd_last(&r[252:249]),
		.wr_req_valid(wr_req_valid), .wr_req_ready(r[253]), .wr_req_addr(wr_req_addr),
		.wr_req_len(wr_req_len), .wr_valid(wr_valid), .wr_ready(r[254]), .wr_data(wr_data),
		.wr_last(wr_last),
		.rec_valid(rec_valid), .rec_data(rec_data), .rec_blk(rec_blk), .rec_mbx(rec_mbx),
		.rec_mby(rec_mby),
		.sim_n_err(sim_n_err)
	);

	wire [506:0] o = {
		busy, done, st_dropped, err_framing, err_watchdog, err_overflow, err_unsupported,
		st_bits, st_cycles, st_mb_count, st_skip_count, st_intra_count, st_max_mb_cycles,
		pix_ready, nal_valid, nal_last, rd_req_valid, rd_ready, wr_req_valid, wr_valid, wr_last,
		nal_data, rd_req_addr, wr_req_addr, sim_n_err, nal_keep, rd_req_len, wr_req_len, wr_data,
		rec_valid, rec_data, rec_blk, rec_mbx, rec_mby};	// 507 bits

	// register, then XOR-reduce 6:1 per stage: 507 -> 85 -> 15 -> 2
	reg [506:0] o0;
	reg [84:0]  o1;
	reg [14:0]  o2;
	wire [509:0] o0p = {3'b0, o0};
	wire [89:0]  o1p = {5'b0, o1};
	integer i;
	always @(posedge clk) begin
		o0 <= o;
		for (i = 0; i < 85; i = i + 1) o1[i] <= ^o0p[6*i +: 6];
		for (i = 0; i < 15; i = i + 1) o2[i] <= ^o1p[6*i +: 6];
		out <= {^o2[14:7], ^o2[6:0]};
	end
endmodule
