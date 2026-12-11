// Place-and-route harness for timing/resource evaluation of the mode A core
// h264_core (Phase 6b step 8). Not a functional design.
//  - Inputs: four free-running 64-bit LFSRs (different taps/seeds, so no
//    two bits are provably equal or constant) drive every core input
//    straight from flip-flops.
//  - Outputs: every core output is registered, then XOR-reduced six bits
//    per LUT per stage, registered after each stage, down to two pins.
// So every timed path starts and ends at a flip-flop and the harness adds at
// most one LUT level on either side of the core; nothing of the core can be
// optimised away. rst and start are registered AND terms of LFSR bits (rare
// pulses).
module h264_core_timing_top (
	input  wire       clk,	// PYNQ-Z1 sysclk pin
	output reg  [1:0] led
);
	// x^64 + x^63 + x^61 + x^60 + 1 (maximal). No initial values: yosys's
	// DSP packer asserts when it absorbs a flip-flop with a nonzero init
	// (xilinx_dsp.cc:400), and these feed core multipliers directly. An
	// all-zero LFSR loads its seed instead.
	reg [63:0] a, b, c, d;
	always @(posedge clk) begin
		a <= ~|a ? 64'h0000_0000_0000_0001 : {a[62:0], a[63] ^ a[62] ^ a[60] ^ a[59]};
		b <= ~|b ? 64'h0123_4567_89ab_cdef : {b[62:0], b[63] ^ b[62] ^ b[60] ^ b[59]};
		c <= ~|c ? 64'hdead_beef_0bad_f00d : {c[0], c[63:1]} ^ (c[0] ? 64'hd800_0000_0000_0000 : 64'h0);	// Galois
		d <= ~|d ? 64'h5a5a_a5a5_3c3c_c3c3 : {d[0], d[63:1]} ^ (d[0] ? 64'hd800_0000_0000_0000 : 64'h0);
	end
	wire [255:0] r = {d, c, b, a};
	// rst and start from one flip-flop each (as from a register block): as
	// combinational ANDs of LFSR bits they added two LUT levels and a
	// huge-fan-out net to the core's reset paths (step 8 run 2, family 3)
	reg rst_r, start_r;
	always @(posedge clk) begin
		rst_r <= &r[7:0];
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
		led <= {^o2[14:7], ^o2[6:0]};
	end
endmodule
