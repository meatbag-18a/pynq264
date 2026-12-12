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
//  - FE_STANDIN = 1 (closure plan A5; default 0 = the netlist as before): fe_standin.v, an
//    area stand-in for the Phase 7 front end (colour converter, input-frame writer, feeder,
//    AXI masters, NAL writer, registers), takes the place of the kept sink on the video tap
//    and of the LFSRs on the core's pixel, NAL, reference-store and per-frame control
//    ports; its harness outputs are XORed into the same two pins.
//  - STATUS_GP0 = 1 (default): the bring-up status words in the capture engine's registers
//    (hdmi_rx_board STATUS_GP0), the board check's view of a DEBUG = 0 build.
module mode_a_draft_top #(
	parameter integer FE_STANDIN = 0,
	parameter integer STATUS_GP0 = 1
) (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb,
	output wire [1:0] ja	// XOR of every core output (PMOD JA1, JA2)
);
	wire cclk, clocked, vclk, pclk;
	wire [27:0] vtap;
	wire [52:0] vmode;
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(1), .DEBUG(0), .MSYS_CORE(1),
		.STATUS_GP0(STATUS_GP0)) b (
		.sysclk(sysclk), .hdmi_in_clk_p(hdmi_in_clk_p), .hdmi_in_clk_n(hdmi_in_clk_n),
		.hdmi_in_data_p(hdmi_in_data_p), .hdmi_in_data_n(hdmi_in_data_n), .hdmi_in_hpd(hdmi_in_hpd),
		.hdmi_in_scl(hdmi_in_scl), .hdmi_in_sda(hdmi_in_sda), .hdmi_out_hpd(hdmi_out_hpd),
		.hdmi_out_scl(hdmi_out_scl), .hdmi_out_sda(hdmi_out_sda), .hdmi_out_clk_p(hdmi_out_clk_p),
		.hdmi_out_clk_n(hdmi_out_clk_n), .hdmi_out_data_p(hdmi_out_data_p), .hdmi_out_data_n(hdmi_out_data_n),
		.btn(btn), .led(led), .rgb(rgb), .clk_core(cclk), .clk_core_locked(clocked), .ps_clk(pclk),
		.vid_clk(vclk), .vid_rst(), .vid_tap(vtap), .vid_mode(vmode));

	wire crst;
	reset_sync rcore (.clk(cclk), .arst(~clocked), .rst(crst));

	wire [1:0]   hja;
	wire [234:0] fe_in;
	wire [326:0] fe_out;
	mode_a_draft_core #(.FE(FE_STANDIN)) h (.clk(cclk), .rst(crst), .out(hja), .fe_in(fe_in), .fe_out(fe_out));

	generate if (FE_STANDIN) begin : fe
		wire opx, ops, oc;
		fe_standin s (.clk_px(vclk), .vtap(vtap), .vmode(vmode), .clk_ps(pclk), .clk_core(cclk),
			.rst_core(crst), .core_in(fe_in), .core_out(fe_out), .obs_px(opx), .obs_ps(ops), .obs_core(oc));
		// one registered bit per clock domain, on the two pins
		assign ja = hja ^ {oc ^ ops, opx};
	end else begin : nofe
		// stand-in for the colour converter: keeps the video tap and the mode detector
		(* keep *) reg [27:0] vtap_sink = 28'd0;
		(* keep *) reg [52:0] vmode_sink = 53'd0;
		always @(posedge vclk) begin
			vtap_sink  <= vtap;
			vmode_sink <= vmode;
		end
		assign fe_in = 235'd0;
		assign ja = hja;
	end endgenerate
endmodule

// h264_core with the input and output harness of h264_core_timing_top.v, plus a reset.
// FE = 1: the pixel input, NAL ready, reference-store responses and per-frame control come
// from `fe_in` (the front-end stand-in) instead of the LFSRs; `fe_out` are the core's
// outputs for it (always driven). Bit maps below.
module mode_a_draft_core #(
	parameter integer FE = 0
) (
	input  wire         clk,
	input  wire         rst,
	output reg  [1:0]   out,
	input  wire [234:0] fe_in,
	output wire [326:0] fe_out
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

	// core inputs: LFSR bits, or with FE the stand-in's
	//   fe_in [0] pix_valid [32:1] pix_data [33] pix_sof [34] pix_eol [35] nal_ready
	//         [36] rd_req_ready [37] rd_valid [101:38] rd_data [102] rd_last [103] wr_req_ready
	//         [104] wr_ready [111:105] mb_width [118:112] mb_height [124:119] qp [125] slice_type
	//         [126] idr [130:127] frame_num [146:131] idr_pic_id [170:147] wd_limit
	//         [202:171] ref_base [234:203] rec_base
	wire [234:0] ci = FE ? fe_in :
		{r[141:110], r[109:78], r[77:54], r[53:38], r[37:34], r[33], r[32], r[31:26], r[25:19], r[18:12],
		 r[254], r[253], &r[252:249], r[248:185], r[184], r[183], r[182], &r[181:179], &r[178:175],
		 r[174:143], r[142]};

	h264_core core (
		.clk(clk),
		.rst(rst_r),
		.start(start_r),
		.busy(busy), .done(done),
		.mb_width(ci[111:105]), .mb_height(ci[118:112]), .qp(ci[124:119]),
		.slice_type(ci[125]), .idr(ci[126]), .frame_num(ci[130:127]), .idr_pic_id(ci[146:131]),
		.wd_limit(ci[170:147]), .ref_base(ci[202:171]), .rec_base(ci[234:203]),
		.st_bits(st_bits), .st_mb_count(st_mb_count), .st_skip_count(st_skip_count),
		.st_intra_count(st_intra_count), .st_cycles(st_cycles), .st_max_mb_cycles(st_max_mb_cycles),
		.st_dropped(st_dropped), .err_framing(err_framing), .err_watchdog(err_watchdog),
		.err_overflow(err_overflow), .err_unsupported(err_unsupported),
		.pix_valid(ci[0]), .pix_ready(pix_ready), .pix_data(ci[32:1]),
		.pix_sof(ci[33]), .pix_eol(ci[34]),
		.nal_valid(nal_valid), .nal_ready(ci[35]), .nal_data(nal_data), .nal_keep(nal_keep),
		.nal_last(nal_last),
		.rd_req_valid(rd_req_valid), .rd_req_ready(ci[36]), .rd_req_addr(rd_req_addr),
		.rd_req_len(rd_req_len), .rd_valid(ci[37]), .rd_ready(rd_ready), .rd_data(ci[101:38]),
		.rd_last(ci[102]),
		.wr_req_valid(wr_req_valid), .wr_req_ready(ci[103]), .wr_req_addr(wr_req_addr),
		.wr_req_len(wr_req_len), .wr_valid(wr_valid), .wr_ready(ci[104]), .wr_data(wr_data),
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

	//   fe_out [0] pix_ready [1] nal_valid [2] nal_last [6:3] nal_keep [38:7] nal_data
	//          [39] rd_req_valid [71:40] rd_req_addr [77:72] rd_req_len [78] rd_ready
	//          [79] wr_req_valid [111:80] wr_req_addr [117:112] wr_req_len [118] wr_valid
	//          [119] wr_last [183:120] wr_data [184] busy [185] done [186] st_dropped
	//          [190:187] err_{framing, watchdog, overflow, unsupported} [222:191] st_bits
	//          [254:223] st_cycles [270:255] st_mb_count [286:271] st_skip_count
	//          [302:287] st_intra_count [326:303] st_max_mb_cycles
	assign fe_out = {st_max_mb_cycles, st_intra_count, st_skip_count, st_mb_count, st_cycles, st_bits,
		err_framing, err_watchdog, err_overflow, err_unsupported, st_dropped, done, busy,
		wr_data, wr_last, wr_valid, wr_req_len, wr_req_addr, wr_req_valid, rd_ready, rd_req_len,
		rd_req_addr, rd_req_valid, nal_data, nal_keep, nal_last, nal_valid, pix_ready};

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
