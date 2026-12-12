// Area stand-in for the Phase 7 front end that the mode A draft top lacks (closure plan A5;
// docs/phases/07-results.md "A5"): colour converter, raster -> MB-tiled input-frame writer,
// MB feeder, the reference store's two AXI masters, the NAL writer and the encoder's register
// block with the frame sequencer. NOT the functional design: every block is a sketch of
// the real one's datapath (the same registers, adders, multipliers, memories, FIFOs and
// handshakes, in the clock domain the real block will live in), written to have its size
// and shape, not to be correct. Nothing here has been checked against a model, and it
// must not be used as a starting point without that.
//
// Clock domains, as planned for Phase 7:
//   clk_px    colour conversion (9 DSP48E1: 3 x 3 matrix with offsets), 4:2:0 (one RAMB18
//             line buffer), the writer's byte packers and the write side of its two FIFOs
//   clk_ps    FCLK0: input-frame AXI write master (HP1 in the plan), GP0 register block
//   clk_core  feeder + its AXI read master, reference read / recon write masters, NAL
//             writer + its AXI write master, frame sequencer
// The PS7 side of every AXI port is a harness here (the draft's ps7_axi has HP0 and GP0
// only): inputs from LFSRs, outputs registered and XOR-reduced into obs_*; so the pull of
// those ports towards the PS7 is not modelled. The core side is real: `core_in` drives
// h264_core's pixel input, NAL ready, reference-store channels and per-frame control,
// `core_out` are its outputs (bit maps: mode_a_draft_core in mode_a_draft_top.v).
`default_nettype none

// ---------------------------------------------------------------- harness pieces
module fes_lfsr #(parameter [63:0] SEED = 64'h1) (input wire clk, output reg [63:0] q);
	initial q = SEED;
	always @(posedge clk) q <= ~|q ? SEED : {q[62:0], q[63] ^ q[62] ^ q[60] ^ q[59]};
endmodule

// registered, then XOR-reduced 6:1 and to one bit
module fes_xor #(parameter integer W = 64) (input wire clk, input wire [W-1:0] d, output reg q);
	localparam integer N1 = (W + 5) / 6;
	reg  [W-1:0]      r0 = 0;
	reg  [N1-1:0]     r1 = 0;
	wire [6*N1+5:0]   p = r0;
	integer i;
	initial q = 1'b0;
	always @(posedge clk) begin
		r0 <= d;
		for (i = 0; i < N1; i = i + 1) r1[i] <= ^p[6*i +: 6];
		q <= ^r1;
	end
endmodule

// Allowance filler (fe_standin PAD): D registered stages of W LUT6s, each a fixed function
// of six bits of the stage before; stands for what the sketches below leave out (error and
// abort paths, padding rows, AW/W overlap, ...: docs/phases/07-results.md "A5").
module fes_pad #(parameter integer W = 48, parameter integer D = 3) (
	input  wire         clk,
	input  wire [W-1:0] d,
	output reg          q
);
	reg [W*(D+1)-1:0] s = 0;
	genvar i, j;
	generate for (i = 0; i < D; i = i + 1) begin : st
		for (j = 0; j < W; j = j + 1) begin : b
			wire [W-1:0] p = s[W*i +: W];
			always @(posedge clk)
				s[W*(i+1) + j] <= (p[j] & p[(j + 1) % W]) ^ (p[(j + 3) % W] | p[(j + 7) % W]) ^
				                  (p[(j + 12) % W] & ~p[(j + 20) % W]);
		end
	end endgenerate
	initial q = 1'b0;
	always @(posedge clk) begin
		s[W-1:0] <= d;
		q <= ^s[W*D +: W];
	end
endmodule

// dual-clock FIFO, Gray pointers, block RAM with its output register as the head
module fes_afifo #(parameter integer W = 68, parameter integer AW = 9) (
	input  wire         wclk,
	input  wire         push,
	input  wire [W-1:0] din,
	output wire         full,
	input  wire         rclk,
	input  wire         pop,
	output reg  [W-1:0] dout,
	output reg          valid
);
	reg [W-1:0] mem [0:(1<<AW)-1];
	reg [AW:0]  wbin = 0, wgray = 0, rbin = 0, rgray = 0;
	(* ASYNC_REG = "TRUE" *) reg [AW:0] rg1 = 0, rg2 = 0, wg1 = 0, wg2 = 0;
	wire [AW:0] wnext = wbin + 1'b1, rnext = rbin + 1'b1;
	assign full = wgray == {~rg2[AW:AW-1], rg2[AW-2:0]};
	wire we = push && !full;
	always @(posedge wclk)
		if (we) mem[wbin[AW-1:0]] <= din;
	always @(posedge wclk) begin
		rg1 <= rgray;
		rg2 <= rg1;
		if (we) begin
			wbin  <= wnext;
			wgray <= wnext ^ (wnext >> 1);
		end
	end
	wire fetch = (rgray != wg2) && (!valid || pop);
	initial valid = 1'b0;
	always @(posedge rclk)
		if (fetch) dout <= mem[rbin[AW-1:0]];
	always @(posedge rclk) begin
		wg1 <= wgray;
		wg2 <= wg1;
		if (fetch) begin
			rbin  <= rnext;
			rgray <= rnext ^ (rnext >> 1);
			valid <= 1'b1;
		end else if (pop)
			valid <= 1'b0;
	end
endmodule

// ---------------------------------------------------------------- colour converter (clk_px)
// p = a * k + c with input, multiplier and output registers: one DSP48E1 (A/B, M and P
// registers, C port adder).
module fes_mac (
	input  wire               clk,
	input  wire        [7:0]  a,
	input  wire signed [12:0] k,
	input  wire signed [23:0] c,
	output reg  signed [23:0] p
);
	reg signed [8:0]  ar = 0;
	reg signed [12:0] kr = 0;
	reg signed [21:0] m = 0;
	initial p = 0;
	always @(posedge clk) begin
		ar <= {1'b0, a};
		kr <= k;
		m  <= ar * kr;
		p  <= m + c;
	end
endmodule

// RGB / YCbCr 4:4:4 -> YCbCr 4:2:0 (2 x 2 mean), cropped to the active size, every frame or
// every second one. Coefficients Q2.11 by input/output range and input colour space.
module fes_csc (
	input  wire        clk,
	input  wire        de, vs,
	input  wire [23:0] rgb,
	input  wire [2:0]  cfg,        // [0] input limited, [1] output limited, [2] input YCbCr
	input  wire        half,       // encode every second frame
	input  wire [12:0] h_active,
	input  wire [11:0] v_active,
	output reg         y_valid,
	output reg  [7:0]  y,
	output reg         c_valid,
	output reg  [7:0]  cb, cr,
	output reg         sof, eol,
	output reg  [3:0]  row
);
	// {k22 .. k00}: rows Y, Cb, Cr; columns R, G, B
	function [116:0] ktab(input [2:0] c);
		case (c)
			3'd0:    ktab = {-13'sd94, -13'sd930, 13'sd1024, 13'sd1024, -13'sd789, -13'sd235, 13'sd148, 13'sd1465, 13'sd435};
			3'd1:    ktab = {-13'sd109, -13'sd1083, 13'sd1192, 13'sd1192, -13'sd919, -13'sd273, 13'sd172, 13'sd1706, 13'sd507};
			3'd2:    ktab = {-13'sd83, -13'sd817, 13'sd900, 13'sd900, -13'sd693, -13'sd206, 13'sd127, 13'sd1258, 13'sd374};
			3'd3:    ktab = {-13'sd96, -13'sd951, 13'sd1047, 13'sd1047, -13'sd807, -13'sd240, 13'sd148, 13'sd1465, 13'sd435};
			3'd4:    ktab = {13'sd2048, 13'sd0, 13'sd0, 13'sd0, 13'sd2048, 13'sd0, 13'sd0, 13'sd0, 13'sd2048};
			3'd5:    ktab = {13'sd2331, 13'sd0, 13'sd0, 13'sd0, 13'sd2331, 13'sd0, 13'sd0, 13'sd0, 13'sd2385};
			3'd6:    ktab = {13'sd1799, 13'sd0, 13'sd0, 13'sd0, 13'sd1799, 13'sd0, 13'sd0, 13'sd0, 13'sd1759};
			default: ktab = {13'sd2048, 13'sd0, 13'sd0, 13'sd0, 13'sd2048, 13'sd0, 13'sd0, 13'sd0, 13'sd2048};
		endcase
	endfunction
	// offsets (already << 11, with the rounding half): Y, C
	function [47:0] otab(input [2:0] c);
		case (c[1:0])
			2'd0:    otab = {24'sd263168, 24'sd1024};
			2'd1:    otab = {24'sd263168, -24'sd37130};
			2'd2:    otab = {24'sd263168, 24'sd33792};
			default: otab = {24'sd263168, 24'sd1024};
		endcase
	endfunction
	reg [116:0] k = 0;
	reg [47:0]  o = 0;
	reg [23:0]  p0 = 0, p1 = 0, p2 = 0;
	reg [7:0]   dv = 0, vv = 0;
	always @(posedge clk) begin
		k  <= ktab(cfg);
		o  <= otab(cfg);
		p0 <= rgb;
		p1 <= p0;
		p2 <= p1;
		dv <= {dv[6:0], de};
		vv <= {vv[6:0], vs};
	end
	// three chained multiply-adds per output: R at t, G one clock later, B two
	wire [24*9-1:0] s;
	genvar j;
	generate for (j = 0; j < 3; j = j + 1) begin : row3
		fes_mac m0 (.clk(clk), .a(p0[23:16]), .k(k[39*j +: 13]),      .c(j == 0 ? o[23:0] : o[47:24]), .p(s[72*j +: 24]));
		fes_mac m1 (.clk(clk), .a(p1[15:8]),  .k(k[39*j + 13 +: 13]), .c(s[72*j +: 24]),      .p(s[72*j + 24 +: 24]));
		fes_mac m2 (.clk(clk), .a(p2[7:0]),   .k(k[39*j + 26 +: 13]), .c(s[72*j + 24 +: 24]), .p(s[72*j + 48 +: 24]));
	end endgenerate
	function [7:0] clamp(input signed [23:0] v);
		clamp = v[23] ? 8'd0 : |v[22:19] ? 8'd255 : v[18:11];
	endfunction
	reg [7:0] yq = 0, cbq = 0, crq = 0;
	always @(posedge clk) begin
		yq  <= clamp(s[48 +: 24]);
		cbq <= clamp(s[120 +: 24]);
		crq <= clamp(s[192 +: 24]);
	end
	// position, crop, frame selection (on the converted stream: dv[6], vv[6])
	wire        d = dv[6];
	reg  [12:0] x = 0;
	reg  [11:0] yl = 0;
	reg         take = 1'b0, first = 1'b0, had = 1'b0;
	wire        act = d && x < h_active && yl < v_active && take;
	// 4:2:0: horizontal pair sums, the even line's sums in the line buffer
	reg  [17:0] lb [0:1023];
	reg  [17:0] lbq = 0;
	reg  [7:0]  cbs = 0, crs = 0;
	wire [8:0]  cbh = cbs + cbq, crh = crs + crq;
	wire [9:0]  cb4 = lbq[8:0] + cbh + 10'd2, cr4 = lbq[17:9] + crh + 10'd2;
`ifndef SYNTHESIS
	integer ii;
	initial for (ii = 0; ii < 1024; ii = ii + 1) lb[ii] = 0;
`endif
	always @(posedge clk) begin
		lbq <= lb[x[10:1]];
		if (act && x[0] && !yl[0])
			lb[x[10:1]] <= {crh, cbh};
	end
	initial {y_valid, c_valid, sof, eol, y, cb, cr, row} = 0;
	always @(posedge clk) begin
		if (vv[6] && !vv[7]) begin
			yl    <= 0;
			take  <= half ? ~take : 1'b1;
			first <= 1'b1;
		end
		if (d) begin
			x   <= x + 13'd1;
			had <= 1'b1;
		end else begin
			x <= 0;
			if (had) yl <= yl + 12'd1;
			had <= 1'b0;
		end
		if (act) begin
			first <= 1'b0;
			if (!x[0]) begin
				cbs <= cbq;
				crs <= crq;
			end
		end
		y_valid <= act;
		y       <= yq;
		sof     <= act && first;
		eol     <= act && x == h_active - 13'd1;
		row     <= yl[3:0];
		c_valid <= act && x[0] && yl[0];
		cb      <= cb4[9:2];
		cr      <= cr4[9:2];
	end
endmodule

// ---------------------------------------------------------------- input-frame writer
// clk_px: 8 samples -> one 64-bit word, into a luma and a chroma FIFO. clk: one AXI write
// per MB row segment (luma 2 beats at MB + 16 * row, chroma 1 beat at MB + 256 / 320 +
// 8 * row), MB-tiled addresses by accumulation; three input buffers 4 MiB apart, a frame
// is dropped when none is free.
module fes_inwr (
	input  wire        clk_px,
	input  wire        y_valid,
	input  wire [7:0]  y,
	input  wire        c_valid,
	input  wire [7:0]  cb, cr,
	input  wire        sof, eol,
	input  wire [3:0]  row,
	input  wire        clk,
	input  wire [19:0] base,
	input  wire [32:0] pts,
	input  wire        rel_tog,        // (other clock) a buffer was read out
	input  wire [1:0]  rel_buf,
	output reg         rdy_tog,
	output reg  [1:0]  rdy_buf,
	output reg  [32:0] rdy_pts,
	output reg  [31:0] drops,
	output reg         err,
	output reg  [31:0] awaddr,
	output reg  [3:0]  awlen,
	output reg         awvalid,
	input  wire        awready,
	output wire [63:0] wdata,
	output wire        wlast,
	output wire        wvalid,
	input  wire        wready,
	input  wire        bvalid,
	input  wire [1:0]  bresp
);
	// ---- clk_px: packers
	reg [63:0] ysh = 0, cbsh = 0, crsh = 0;
	reg [2:0]  yn = 0, cn = 0;
	reg        ysof = 1'b0, ypush = 1'b0, cpush = 1'b0, crpend = 1'b0;
	reg [69:0] yw = 0;
	reg [67:0] cw = 0;
	always @(posedge clk_px) begin
		ypush <= 1'b0;
		cpush <= 1'b0;
		if (y_valid) begin
			ysh <= {y, ysh[63:8]};
			yn  <= yn + 3'd1;
			if (sof) ysof <= 1'b1;
			if (yn == 3'd7) begin
				yw    <= {ysof | sof, eol, row, y, ysh[63:8]};
				ypush <= 1'b1;
				ysof  <= 1'b0;
			end
		end
		if (c_valid) begin
			cbsh <= {cb, cbsh[63:8]};
			crsh <= {cr, crsh[63:8]};
			cn   <= cn + 3'd1;
			if (cn == 3'd7) begin
				cw     <= {1'b0, row[3:1], cb, cbsh[63:8]};
				cpush  <= 1'b1;
				crpend <= 1'b1;
			end
		end
		if (crpend && !(c_valid && cn == 3'd7)) begin
			cw     <= {1'b1, row[3:1], crsh};
			cpush  <= 1'b1;
			crpend <= 1'b0;
		end
	end
	wire        yv, cv, ypop, cpop;
	wire [69:0] yd;
	wire [67:0] cd;
	fes_afifo #(.W(70), .AW(9)) fy (.wclk(clk_px), .push(ypush), .din(yw), .full(),
		.rclk(clk), .pop(ypop), .dout(yd), .valid(yv));
	fes_afifo #(.W(68), .AW(9)) fc (.wclk(clk_px), .push(cpush), .din(cw), .full(),
		.rclk(clk), .pop(cpop), .dout(cd), .valid(cv));

	// ---- clk: buffers
	wire rel_s;
	sync_bits sr (.clk(clk), .d(rel_tog), .q(rel_s));
	reg        rel_d = 1'b0;
	reg [2:0]  free = 3'b111;
	reg [1:0]  wbuf = 2'd0;
	reg        open = 1'b0, dropping = 1'b0;
	reg [32:0] pts_l = 0;
	wire [1:0] pick = free[0] ? 2'd0 : free[1] ? 2'd1 : 2'd2;
	// ---- addresses
	reg [31:0] ymb = 0, yrow = 0, cmb = 0, crowb = 0;
	wire [31:0] yaddr = ymb + {24'd0, yd[67:64], 4'd0};
	wire [31:0] caddr = cmb + {22'd0, 1'b1, cd[67], cd[66:64], 3'd0};
	// ---- write FSM
	localparam [1:0] IDLE = 2'd0, AW = 2'd1, WY = 2'd2, WC = 2'd3;
	reg [1:0]  st = IDLE;
	reg        beat = 1'b0, wsent = 1'b0;
	wire       ysofw = yv && yd[69];
	assign wvalid = (st == WY && yv) || (st == WC && cv);
	assign wdata  = st == WC ? cd[63:0] : yd[63:0];
	assign wlast  = st == WC || beat;
	wire   wfire  = wvalid && wready;
	wire   skip   = st == IDLE && dropping && yv && !ysofw;
	assign ypop   = (st == WY && wfire) || skip;
	assign cpop   = (st == WC && wfire) || (st == IDLE && dropping && cv);
	initial {rdy_tog, rdy_buf, rdy_pts, drops, err, awaddr, awlen, awvalid} = 0;
	always @(posedge clk) begin
		rel_d <= rel_s;
		if (rel_s != rel_d) free[rel_buf] <= 1'b1;
		if (awvalid && awready) awvalid <= 1'b0;
		if (bvalid && bresp != 2'b00) err <= 1'b1;
		case (st)
			IDLE: if (ysofw && !wsent) begin
				// frame boundary: hand the finished buffer over, take a free one
				if (open) begin
					rdy_tog <= ~rdy_tog;
					rdy_buf <= wbuf;
					rdy_pts <= pts_l;
					free[wbuf] <= 1'b0;
				end
				open     <= |free;
				dropping <= ~|free;
				if (~|free) drops <= drops + 32'd1;
				wbuf  <= pick;
				pts_l <= pts;
				ymb   <= {base, 12'd0} + {8'd0, pick, 22'd0};
				yrow  <= {base, 12'd0} + {8'd0, pick, 22'd0};
				cmb   <= {base, 12'd0} + {8'd0, pick, 22'd0};
				crowb <= {base, 12'd0} + {8'd0, pick, 22'd0};
				wsent <= 1'b1;
			end else if (yv && !dropping) begin
				awaddr <= yaddr; awlen <= 4'd1; awvalid <= 1'b1;
				st <= WY; beat <= 1'b0;
			end else if (cv && !dropping) begin
				awaddr <= caddr; awlen <= 4'd0; awvalid <= 1'b1;
				st <= WC;
			end
			WY: if (wfire) begin
				wsent <= 1'b0;
				beat  <= 1'b1;
				if (beat) begin
					st <= IDLE;
					if (yd[68]) begin                      // end of line
						ymb <= yd[67:64] == 4'd15 ? ymb + 32'd384 : yrow;
						if (yd[67:64] == 4'd15) yrow <= ymb + 32'd384;
					end else
						ymb <= ymb + 32'd384;
				end
			end
			WC: if (wfire) begin
				st <= IDLE;
				if (cd[67]) begin
					// after the Cr word: next MB; the chroma row follows the luma row base
					cmb <= cmb + 32'd384 == ymb ? crowb : cmb + 32'd384;
					if (cd[66:64] == 3'd7) crowb <= yrow;
				end
			end
			default: st <= IDLE;
		endcase
	end
endmodule

// ---------------------------------------------------------------- AXI3 burst masters
// One request = `req_len` + 1 64-bit beats from `req_addr`, split into bursts of <= 16.
module fes_axi_rdm (
	input  wire        clk, rst,
	input  wire        req_valid,
	output wire        req_ready,
	input  wire [31:0] req_addr,
	input  wire [5:0]  req_len,
	output wire        d_valid,
	input  wire        d_ready,
	output wire [63:0] d_data,
	output wire        d_last,
	output reg         err,
	output reg  [31:0] araddr,
	output reg  [3:0]  arlen,
	output reg         arvalid,
	input  wire        arready,
	input  wire        rvalid,
	output wire        rready,
	input  wire [63:0] rdata,
	input  wire [1:0]  rresp
);
	reg        busy = 1'b0;
	reg [31:0] addr = 0;
	reg [6:0]  rem = 0;
	reg [5:0]  q [0:3];                  // lengths of the requests in flight (<= 4)
	reg [2:0]  qw = 0, qr = 0;
	wire [2:0] qn = qw - qr;
	assign req_ready = !busy && !qn[2];
	wire [6:0] chunk = rem > 7'd16 ? 7'd16 : rem;
	wire [6:0] cm1 = chunk - 7'd1;
	reg        sv = 1'b0, sl = 1'b0;
	reg [63:0] sd = 0;
	reg [5:0]  bc = 0;
	assign rready = !sv || d_ready;
	wire last_beat = bc == q[qr[1:0]];
	assign d_valid = sv;
	assign d_data  = sd;
	assign d_last  = sl;
`ifndef SYNTHESIS
	initial begin q[0] = 0; q[1] = 0; q[2] = 0; q[3] = 0; end
`endif
	initial {err, araddr, arlen, arvalid} = 0;
	always @(posedge clk) begin
		if (req_valid && req_ready) begin
			busy <= 1'b1;
			addr <= req_addr;
			rem  <= {1'b0, req_len} + 7'd1;
			q[qw[1:0]] <= req_len;
			qw   <= qw + 3'd1;
		end
		if (busy && !arvalid && rem != 0) begin
			araddr  <= addr;
			arlen   <= cm1[3:0];
			arvalid <= 1'b1;
			addr    <= addr + {22'd0, chunk, 3'd0};
			rem     <= rem - chunk;
		end
		if (arvalid && arready) begin
			arvalid <= 1'b0;
			if (rem == 0) busy <= 1'b0;
		end
		if (rvalid && rready) begin
			sv <= 1'b1;
			sd <= rdata;
			sl <= last_beat;
			bc <= last_beat ? 6'd0 : bc + 6'd1;
			if (last_beat) qr <= qr + 3'd1;
			if (rresp != 2'b00) err <= 1'b1;
		end else if (d_ready)
			sv <= 1'b0;
		if (rst) begin
			busy <= 1'b0; arvalid <= 1'b0; qw <= 0; qr <= 0; sv <= 1'b0; bc <= 0;
		end
	end
endmodule

module fes_axi_wrm (
	input  wire        clk, rst,
	input  wire        req_valid,
	output wire        req_ready,
	input  wire [31:0] req_addr,
	input  wire [5:0]  req_len,
	input  wire        s_valid,
	output wire        s_ready,
	input  wire [63:0] s_data,
	output reg         err,
	output wire        idle,
	output reg  [31:0] awaddr,
	output reg  [3:0]  awlen,
	output reg         awvalid,
	input  wire        awready,
	output wire [63:0] wdata,
	output wire        wlast,
	output wire        wvalid,
	input  wire        wready,
	input  wire        bvalid,
	input  wire [1:0]  bresp
);
	reg        busy = 1'b0, wact = 1'b0;
	reg [31:0] addr = 0;
	reg [6:0]  rem = 0;
	reg [4:0]  wleft = 0;
	reg [5:0]  outst = 0;
	assign req_ready = !busy;
	wire [6:0] chunk = rem > 7'd16 ? 7'd16 : rem;
	wire [6:0] cm1 = chunk - 7'd1;
	assign wvalid = wact && s_valid;
	assign s_ready = wact && wready;
	assign wdata  = s_data;
	assign wlast  = wleft == 5'd1;
	assign idle   = !busy && outst == 0;
	initial {err, awaddr, awlen, awvalid} = 0;
	always @(posedge clk) begin
		if (req_valid && req_ready) begin
			busy <= 1'b1;
			addr <= req_addr;
			rem  <= {1'b0, req_len} + 7'd1;
		end
		if (busy && !wact && !awvalid && rem != 0) begin
			awaddr  <= addr;
			awlen   <= cm1[3:0];
			awvalid <= 1'b1;
			wact    <= 1'b1;
			wleft   <= chunk[4:0];
			addr    <= addr + {22'd0, chunk, 3'd0};
			rem     <= rem - chunk;
		end
		if (awvalid && awready) awvalid <= 1'b0;
		if (wvalid && wready) begin
			wleft <= wleft - 5'd1;
			if (wleft == 5'd1) begin
				wact <= 1'b0;
				if (rem == 0) busy <= 1'b0;
			end
		end
		outst <= outst + (awvalid && awready) - bvalid;
		if (bvalid && bresp != 2'b00) err <= 1'b1;
		if (rst) begin
			busy <= 1'b0; wact <= 1'b0; awvalid <= 1'b0; outst <= 0;
		end
	end
endmodule

// ---------------------------------------------------------------- MB feeder (clk_core)
// One 384-byte read per MB in MB order, 64-bit beats to the core's 32-bit pixel input.
module fes_feeder (
	input  wire        clk, rst,
	input  wire [6:0]  mb_width, mb_height,
	input  wire [31:0] base,
	input  wire        go,
	output reg         done,
	output reg         rq_valid,
	input  wire        rq_ready,
	output reg  [31:0] rq_addr,
	input  wire        d_valid,
	output wire        d_ready,
	input  wire [63:0] d_data,
	output wire        pix_valid,
	input  wire        pix_ready,
	output wire [31:0] pix_data,
	output wire        pix_sof, pix_eol
);
	reg [6:0]  rx = 0, ry = 0, px = 0, py = 0, bt = 0;
	reg [63:0] w = 0;
	reg        wv = 1'b0, hi = 1'b0;
	wire [6:0] wm1 = mb_width - 7'd1, hm1 = mb_height - 7'd1;
	assign d_ready   = !wv || (pix_ready && hi);
	assign pix_valid = wv;
	assign pix_data  = hi ? w[63:32] : w[31:0];
	assign pix_sof   = px == 0 && py == 0 && bt == 0;
	assign pix_eol   = bt == 7'd95 && px == wm1;
	initial {done, rq_valid, rq_addr} = 0;
	always @(posedge clk) begin
		done <= 1'b0;
		if (go && !rq_valid) begin
			rq_valid <= 1'b1;
			rq_addr  <= base;
			rx <= 0; ry <= 0;
		end else if (rq_valid && rq_ready) begin
			rq_addr <= rq_addr + 32'd384;
			if (rx == wm1) begin
				rx <= 0;
				ry <= ry + 7'd1;
				if (ry == hm1) rq_valid <= 1'b0;
			end else
				rx <= rx + 7'd1;
		end
		if (d_valid && d_ready) begin
			w  <= d_data;
			wv <= 1'b1;
			hi <= 1'b0;
		end else if (pix_valid && pix_ready) begin
			if (hi) wv <= 1'b0;
			hi <= 1'b1;
		end
		if (pix_valid && pix_ready) begin
			if (bt == 7'd95) begin
				bt <= 0;
				if (px == wm1) begin
					px <= 0;
					py <= py == hm1 ? 7'd0 : py + 7'd1;
					done <= py == hm1;
				end else
					px <= px + 7'd1;
			end else
				bt <= bt + 7'd1;
		end
		if (rst) begin
			rq_valid <= 1'b0; wv <= 1'b0; px <= 0; py <= 0; bt <= 0;
		end
	end
endmodule

// ---------------------------------------------------------------- NAL writer (clk_core)
// 32-bit words with a byte count -> 64-bit beats -> DDR ring through a data FIFO and an AXI
// write master; nal_ready falls when the ring is full. One index entry of nine words per
// frame, written into the index RAM after the frame's last write response.
module fes_nalwr (
	input  wire        clk, rst,
	input  wire        nal_valid,
	output wire        nal_ready,
	input  wire [31:0] nal_data,
	input  wire [3:0]  nal_keep,
	input  wire        nal_last,
	input  wire [19:0] ring_base,
	input  wire [31:0] ring_size,
	input  wire [31:0] rd_ptr,
	input  wire [32:0] pts,
	input  wire [31:0] info,
	input  wire [15:0] idr_pic_id,
	input  wire [31:0] st_bits, st_cycles, st_counts,
	input  wire [23:0] st_mbcyc,
	output reg         iw,
	output reg  [8:0]  iaddr,
	output reg  [31:0] idata,
	output reg         push_tog,
	output wire        waiting,
	output reg         rq_valid,
	input  wire        rq_ready,
	output reg  [31:0] rq_addr,
	output reg  [5:0]  rq_len,
	output wire        s_valid,
	input  wire        s_ready,
	output wire [63:0] s_data,
	input  wire        wr_idle
);
	reg [95:0] acc = 0;
	reg [3:0]  nb = 0;                    // bytes held
	reg        flush = 1'b0, closing = 1'b0, space_ok = 1'b0;
	reg [31:0] alloc = 0, sent = 0, fstart = 0;
	reg [23:0] flen = 0;
	wire [2:0] nk = nal_keep[3] ? 3'd4 : nal_keep[2] ? 3'd3 : nal_keep[1] ? 3'd2 : {2'd0, nal_keep[0]};
	wire        full;
	wire [10:0] level;
	wire        take = nb >= 4'd8 || (flush && nb != 0);
	wire        push = take && !full;
	assign nal_ready = nb < 4'd8 && !flush && !closing && space_ok;
	assign waiting   = !space_ok;
	wire acc_in = nal_valid && nal_ready;
	cap_fifo #(.W(64), .AW(9)) df (.clk(clk), .clr(rst), .push(push), .din(acc[63:0]), .full(full),
		.pop(s_ready), .dout(s_data), .valid(s_valid), .level(level));
	reg [10:0] reqpend = 0;               // requested, not yet taken from the FIFO
	wire [10:0] unreq = level - reqpend;
	wire [9:0]  to4k = 10'd512 - {1'b0, sent[11:3]};
	wire [10:0] n0 = unreq > 11'd16 ? 11'd16 : unreq;
	wire [10:0] n  = n0 > {1'b0, to4k} ? {1'b0, to4k} : n0;
	wire [10:0] nm1 = n - 11'd1;
	wire        want = unreq >= 11'd16 || (closing && unreq != 0);
	reg [3:0]  iword = 0;
	reg [4:0]  entry = 0;
	reg        iact = 1'b0;
	wire [31:0] mask = ring_size - 32'd1;
	initial {iw, iaddr, idata, push_tog, rq_valid, rq_addr, rq_len} = 0;
	always @(posedge clk) begin
		space_ok <= (alloc - rd_ptr) <= ring_size - 32'd65536;
		if (push) begin
			acc   <= {64'd0, acc[95:64]};
			nb    <= nb >= 4'd8 ? nb - 4'd8 : 4'd0;
			alloc <= alloc + 32'd8;
		end else if (acc_in) begin
			acc  <= acc | ({64'd0, nal_data} << {nb[2:0], 3'd0});
			nb   <= nb + {1'b0, nk};
			flen <= flen + {21'd0, nk};
			if (nal_last) flush <= 1'b1;
		end
		if (flush && nb == 0) begin
			flush   <= 1'b0;
			closing <= 1'b1;
		end
		if (rq_valid && rq_ready) rq_valid <= 1'b0;
		if (want && !rq_valid) begin
			rq_valid <= 1'b1;
			rq_addr  <= {ring_base, 12'd0} + (sent & mask);
			rq_len   <= nm1[5:0];
			sent     <= sent + {18'd0, n, 3'd0};
		end
		reqpend <= reqpend + ((want && !rq_valid) ? n : 11'd0) - (s_valid && s_ready);
		// index entry
		iw <= 1'b0;
		if (closing && !iact && unreq == 0 && reqpend == 0 && wr_idle && !rq_valid) begin
			iact  <= 1'b1;
			iword <= 0;
		end
		if (iact) begin
			iw    <= 1'b1;
			iaddr <= {entry, iword};
			case (iword)
				4'd0:    idata <= fstart & mask;
				4'd1:    idata <= {8'd0, flen};
				4'd2:    idata <= pts[31:0];
				4'd3:    idata <= {info[31:1], pts[32]};
				4'd4:    idata <= {1'b1, 15'd0, idr_pic_id};
				4'd5:    idata <= st_bits;
				4'd6:    idata <= st_cycles;
				4'd7:    idata <= {8'd0, st_mbcyc};
				default: idata <= st_counts;
			endcase
			iword <= iword + 4'd1;
			if (iword == 4'd8) begin
				iact     <= 1'b0;
				closing  <= 1'b0;
				entry    <= entry + 5'd1;
				push_tog <= ~push_tog;
				fstart   <= alloc;
				flen     <= 0;
			end
		end
		if (rst) begin
			nb <= 0; acc <= 0; flush <= 1'b0; closing <= 1'b0; rq_valid <= 1'b0; iact <= 1'b0;
			alloc <= 0; sent <= 0; fstart <= 0; flen <= 0; reqpend <= 0; entry <= 0;
		end
	end
endmodule

// ---------------------------------------------------------------- frame sequencer (clk_core)
module fes_seq (
	input  wire        clk, rst,
	input  wire        en,
	input  wire [5:0]  next_qp,
	input  wire        force_idr,
	input  wire [15:0] idr_interval,
	input  wire [23:0] wd_limit,
	input  wire [19:0] in_base, ref_base,
	input  wire [6:0]  mb_w, mb_h,
	input  wire        frm_go,
	input  wire [1:0]  frm_buf,
	input  wire [32:0] frm_pts,
	input  wire        core_done, core_err,
	input  wire        feed_done,
	output reg         start,
	output wire [129:0] ctl,
	output reg  [31:0] feed_base,
	output reg         feed_go,
	output reg  [32:0] pts_l,
	output wire [31:0] info,
	output reg  [15:0] idr_pic_id,
	output reg         abort_tog, start_tog, rel_tog,
	output reg  [1:0]  rel_buf
);
	reg        run = 1'b0, first = 1'b1, after_err = 1'b0, ping = 1'b0, idr = 1'b0;
	reg [5:0]  qp = 0;
	reg [3:0]  frame_num = 0;
	reg [15:0] idr_cnt = 0;
	reg [7:0]  dropped = 0;
	wire [15:0] cnt1 = idr_cnt + 16'd1;
	wire       want_idr = first || force_idr || after_err || cnt1 >= idr_interval;
	wire [31:0] b0 = {ref_base, 12'd0}, b1 = {ref_base, 12'd0} + 32'h0040_0000;
	assign ctl = {ping ? b0 : b1, ping ? b1 : b0, wd_limit, idr_pic_id, frame_num, idr, ~idr, qp, mb_h, mb_w};
	assign info = {dropped, 4'd0, frame_num, 2'd0, qp, 4'd0, 1'b0, after_err, idr, 1'b0};
	initial {start, feed_base, feed_go, pts_l, idr_pic_id, abort_tog, start_tog, rel_tog, rel_buf} = 0;
	always @(posedge clk) begin
		start   <= 1'b0;
		feed_go <= 1'b0;
		if (frm_go && (run || !en))
			dropped <= dropped == 8'hff ? 8'hff : dropped + 8'd1;
		if (frm_go && !run && en) begin
			run       <= 1'b1;
			start     <= 1'b1;
			feed_go   <= 1'b1;
			start_tog <= ~start_tog;
			qp        <= next_qp;
			idr       <= want_idr;
			frame_num <= want_idr ? 4'd0 : frame_num + 4'd1;
			if (want_idr && !first) idr_pic_id <= idr_pic_id + 16'd1;
			idr_cnt   <= want_idr ? 16'd0 : cnt1;
			first     <= 1'b0;
			after_err <= 1'b0;
			ping      <= ~ping;
			pts_l     <= frm_pts;
			rel_buf   <= frm_buf;
			feed_base <= {in_base, 12'd0} + {8'd0, frm_buf, 22'd0};
		end
		if (run && (core_done || core_err) ) begin
			if (core_err) begin
				after_err <= 1'b1;
				abort_tog <= ~abort_tog;
			end
		end
		if (run && feed_done) begin
			run     <= 1'b0;
			rel_tog <= ~rel_tog;
			dropped <= 0;
		end
		if (rst) begin
			run <= 1'b0; first <= 1'b1; after_err <= 1'b0;
		end
	end
endmodule

// ---------------------------------------------------------------- register block (clk = FCLK0)
// docs/encoder-interface.md's map behind a second gp0_split and an axi_regif; the index
// entry words come from the index RAM's read port.
module fes_regs (
	input  wire        clk,
	input  wire        aresetn,
	input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
	input  wire        awvalid, output wire       awready,
	input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
	input  wire        wvalid,  output wire       wready,
	output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
	input  wire        bready,
	input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
	input  wire        arvalid, output wire       arready,
	output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
	output wire        rlast,  output wire        rvalid, input  wire       rready,
	// configuration
	output reg         en, irq_en,
	output reg  [3:0]  awcache,
	output reg  [19:0] ring_base, in_base, ref_base,
	output reg  [31:0] ring_size,
	output reg  [28:0] rd_ptr,
	output reg  [5:0]  next_qp,
	output reg         force_idr,
	output reg  [15:0] idr_interval,
	output reg  [23:0] wd_limit,
	output reg  [2:0]  csc_cfg,
	output reg         half,
	// status
	input  wire [12:0] h_active,        // (other clock, slow)
	input  wire [11:0] v_active,
	output wire [6:0]  mb_w, mb_h,
	input  wire        push_tog, abort_tog, start_tog, busy_a, waiting_a,   // (other clock)
	input  wire [31:0] drops,
	input  wire        in_err,
	input  wire [32:0] pts_now,
	output wire [8:0]  iraddr,
	input  wire [31:0] idx_q,
	output wire        irq
);
	wire [11:0] s_awid, s_arid;  wire [31:0] s_awaddr, s_araddr;  wire [3:0] s_awlen, s_arlen;
	wire [1:0]  s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready, s_arvalid, s_arready;
	wire [1:0]  s_rvalid, s_rready, s_rlast;
	wire [31:0] s_wdata;  wire [3:0] s_wstrb;  wire s_wlast;
	wire [23:0] s_bid, s_rid;  wire [3:0] s_bresp, s_rresp;  wire [63:0] s_rdata;
	gp0_split #(.S1_MASK(32'h3FFF_F000), .S1_MATCH(32'h03C1_0000)) split (.aclk(clk), .aresetn(aresetn),
		.m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awvalid(awvalid), .m_awready(awready),
		.m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast), .m_wvalid(wvalid), .m_wready(wready),
		.m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
		.m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arvalid(arvalid), .m_arready(arready),
		.m_rid(rid), .m_rdata(rdata), .m_rresp(rresp), .m_rlast(rlast), .m_rvalid(rvalid), .m_rready(rready),
		.s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awvalid(s_awvalid), .s_awready(s_awready),
		.s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid), .s_wready(s_wready),
		.s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
		.s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arvalid(s_arvalid), .s_arready(s_arready),
		.s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast), .s_rvalid(s_rvalid),
		.s_rready(s_rready));
	// slave 0 would be the capture engine: answers nothing here
	assign {s_awready[0], s_wready[0], s_bvalid[0], s_arready[0], s_rvalid[0], s_rlast[0]} = 6'd0;
	assign s_bid[11:0] = 12'd0;  assign s_bresp[1:0] = 2'd0;  assign s_rid[11:0] = 12'd0;
	assign s_rdata[31:0] = 32'd0;  assign s_rresp[1:0] = 2'd0;
	wire        r_wr, r_rd;
	wire [7:2]  r_waddr, r_raddr;
	wire [31:0] r_wdata;
	reg  [31:0] r_rdata;
	axi_regif #(.AB(8)) regif (.aclk(clk), .aresetn(aresetn),
		.awid(s_awid), .awaddr(s_awaddr), .awlen(s_awlen), .awvalid(s_awvalid[1]), .awready(s_awready[1]),
		.s_wdata(s_wdata), .wstrb(s_wstrb), .wlast(s_wlast), .wvalid(s_wvalid[1]), .wready(s_wready[1]),
		.bid(s_bid[23:12]), .bresp(s_bresp[3:2]), .bvalid(s_bvalid[1]), .bready(s_bready[1]),
		.arid(s_arid), .araddr(s_araddr), .arlen(s_arlen), .arvalid(s_arvalid[1]), .arready(s_arready[1]),
		.rid(s_rid[23:12]), .s_rdata(s_rdata[63:32]), .rresp(s_rresp[3:2]), .rlast(s_rlast[1]),
		.rvalid(s_rvalid[1]), .rready(s_rready[1]),
		.wr(r_wr), .waddr(r_waddr), .wdata(r_wdata), .rd(r_rd), .raddr(r_raddr), .rdata(r_rdata));

	wire [24:0] size_s;
	sync_bits #(25) ss (.clk(clk), .d({v_active, h_active}), .q(size_s));
	wire [12:0] hp15 = size_s[12:0] + 13'd15;
	wire [11:0] vp15 = size_s[24:13] + 12'd15;
	assign mb_w = hp15[10:4];
	assign mb_h = vp15[10:4];
	wire [4:0] ev;
	sync_bits #(5) se (.clk(clk), .d({waiting_a, busy_a, start_tog, abort_tog, push_tog}), .q(ev));
	reg [2:0]  ev_d = 0;
	reg [4:0]  head = 0;
	reg [5:0]  count = 0;
	reg [31:0] frames = 0, aborts = 0, axi_err = 0;
	reg        rst_busy = 1'b0, pts_hi = 1'b0, in_err_d = 1'b0;
	wire       pop = r_wr && r_waddr == 6'h15 && count != 0;
	assign iraddr = {head, s_araddr[5:2]};
	assign irq = irq_en && count != 0;
	initial {en, irq_en, awcache, ring_base, in_base, ref_base, ring_size, rd_ptr, next_qp, force_idr,
	         idr_interval, wd_limit, csc_cfg, half} = 0;
	always @(posedge clk) begin
		ev_d <= ev[2:0];
		in_err_d <= in_err;
		if (ev[0] != ev_d[0]) frames <= frames + 32'd1;
		if (ev[1] != ev_d[1]) aborts <= aborts + 32'd1;
		if (ev[2] != ev_d[2]) force_idr <= 1'b0;
		if (in_err && !in_err_d) axi_err <= axi_err + 32'd1;
		count <= count + (ev[0] != ev_d[0]) - pop;
		if (pop) head <= head + 5'd1;
		if (r_rd && r_raddr == 6'h1B) pts_hi <= pts_now[32];
		rst_busy <= 1'b0;
		if (r_wr) case (r_waddr)
			6'h02: begin
				en <= r_wdata[0]; irq_en <= r_wdata[1]; awcache <= r_wdata[19:16];
				half <= r_wdata[24]; csc_cfg <= r_wdata[30:28];
				if (r_wdata[8]) rst_busy <= 1'b1;
			end
			6'h04: ring_base <= r_wdata[31:12];
			6'h05: ring_size <= r_wdata;
			6'h06: rd_ptr <= r_wdata[31:3];
			6'h08: begin next_qp <= r_wdata[5:0]; if (r_wdata[8]) force_idr <= 1'b1; end
			6'h09: idr_interval <= r_wdata[15:0];
			6'h0B: wd_limit <= r_wdata[23:0];
			6'h1D: in_base <= r_wdata[31:12];
			6'h1E: ref_base <= r_wdata[31:12];
			default: ;
		endcase
		if (rst_busy || !aresetn) begin
			head <= 0; count <= 0; frames <= 0; aborts <= 0; axi_err <= 0; rd_ptr <= 0;
		end
		if (!aresetn) begin
			en <= 1'b0; irq_en <= 1'b0;
		end
	end
	always @(*) begin
		case (r_raddr)
			6'h00: r_rdata = 32'h5645_4E43;
			6'h01: r_rdata = 32'h0005_0001;
			6'h02: r_rdata = {1'b0, csc_cfg, 3'd0, half, 4'd0, awcache, 7'd0, rst_busy, 6'd0, irq_en, en};
			6'h03: r_rdata = {10'd0, count, 10'd0, ev[4], ev[3], irq, in_err, rst_busy, en};
			6'h04: r_rdata = {ring_base, 12'd0};
			6'h05: r_rdata = ring_size;
			6'h06: r_rdata = {rd_ptr, 3'd0};
			6'h08: r_rdata = {23'd0, force_idr, 2'd0, next_qp};
			6'h09: r_rdata = {16'd0, idr_interval};
			6'h0A: r_rdata = {4'd0, size_s[24:13], 3'd0, size_s[12:0]};
			6'h0B: r_rdata = {8'd0, wd_limit};
			6'h0C, 6'h0D, 6'h0E, 6'h0F, 6'h10, 6'h11, 6'h12, 6'h13, 6'h14: r_rdata = idx_q;
			6'h16: r_rdata = frames;
			6'h17: r_rdata = drops;
			6'h18: r_rdata = aborts;
			6'h19: r_rdata = axi_err;
			6'h1B: r_rdata = pts_now[31:0];
			6'h1C: r_rdata = {31'd0, pts_hi};
			6'h1D: r_rdata = {in_base, 12'd0};
			6'h1E: r_rdata = {ref_base, 12'd0};
			default: r_rdata = 32'd0;
		endcase
	end
endmodule

// ---------------------------------------------------------------- the stand-in
module fe_standin #(
	parameter integer PAD = 1        // the allowance filler (fes_pad) in each clock domain
) (
	input  wire         clk_px,
	input  wire [27:0]  vtap,        // {de, hsync, vsync, hdmi, rgb}
	input  wire [52:0]  vmode,       // {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total}
	input  wire         clk_ps,
	input  wire         clk_core,
	input  wire         rst_core,
	output wire [234:0] core_in,
	input  wire [326:0] core_out,
	output wire         obs_px, obs_ps, obs_core
);
	wire [12:0] h_active = vmode[25:13];
	wire [11:0] v_active = vmode[49:38];
	wire        de = vtap[27], vs = vtap[25] ^ vmode[50];

	// ---- harness inputs: the PS7 side of GP0 and of the HP ports, the PTS
	wire [191:0] hp;     // clk_ps
	wire [191:0] hc;     // clk_core
	fes_lfsr #(.SEED(64'h1357_9bdf_0246_8ace)) l0 (.clk(clk_ps), .q(hp[63:0]));
	fes_lfsr #(.SEED(64'h0f1e_2d3c_4b5a_6978)) l1 (.clk(clk_ps), .q(hp[127:64]));
	fes_lfsr #(.SEED(64'hfeed_face_cafe_beef)) l2 (.clk(clk_ps), .q(hp[191:128]));
	fes_lfsr #(.SEED(64'h8badf00d_deadc0de))   l3 (.clk(clk_core), .q(hc[63:0]));
	fes_lfsr #(.SEED(64'h0123_4567_89ab_cdef)) l4 (.clk(clk_core), .q(hc[127:64]));
	fes_lfsr #(.SEED(64'h5a5a_a5a5_3c3c_c3c3)) l5 (.clk(clk_core), .q(hc[191:128]));
	reg [7:0] prst = 8'hff;
	always @(posedge clk_ps) prst <= {prst[6:0], 1'b0};
	wire aresetn = ~prst[7];

	// ---- register block (clk_ps)
	wire        en, irq_en, force_idr, half, irq;
	wire [3:0]  awcache;
	wire [19:0] ring_base, in_base, ref_base;
	wire [31:0] ring_size, drops, idx_q;
	wire [28:0] rd_ptr;
	wire [5:0]  next_qp;
	wire [15:0] idr_interval;
	wire [23:0] wd_limit;
	wire [2:0]  csc_cfg;
	wire [6:0]  mb_w, mb_h;
	wire [8:0]  iraddr;
	wire        push_tog, abort_tog, start_tog, waiting, in_err;
	wire [11:0] g_bid, g_rid;
	wire [31:0] g_rdata;
	wire [1:0]  g_bresp, g_rresp;
	wire        g_awready, g_wready, g_bvalid, g_arready, g_rlast, g_rvalid;
	wire [32:0] pts_now = hp[178:146];
	fes_regs regs (.clk(clk_ps), .aresetn(aresetn),
		.awid(hp[11:0]), .awaddr({hp[43:22], 4'd0, hp[17:12]}), .awlen({3'd0, &hp[47:44]}), .awvalid(hp[48]),
		.awready(g_awready), .wdata(hp[80:49]), .wstrb(hp[84:81]), .wlast(hp[85]), .wvalid(hp[86]),
		.wready(g_wready), .bid(g_bid), .bresp(g_bresp), .bvalid(g_bvalid), .bready(hp[87]),
		.arid(hp[99:88]), .araddr({hp[131:110], 4'd0, hp[105:100]}), .arlen({3'd0, &hp[135:132]}),
		.arvalid(hp[136]), .arready(g_arready), .rid(g_rid), .rdata(g_rdata), .rresp(g_rresp),
		.rlast(g_rlast), .rvalid(g_rvalid), .rready(hp[137]),
		.en(en), .irq_en(irq_en), .awcache(awcache), .ring_base(ring_base), .in_base(in_base),
		.ref_base(ref_base), .ring_size(ring_size), .rd_ptr(rd_ptr), .next_qp(next_qp),
		.force_idr(force_idr), .idr_interval(idr_interval), .wd_limit(wd_limit), .csc_cfg(csc_cfg),
		.half(half), .h_active(h_active), .v_active(v_active), .mb_w(mb_w), .mb_h(mb_h),
		.push_tog(push_tog), .abort_tog(abort_tog), .start_tog(start_tog), .busy_a(core_out[184]),
		.waiting_a(waiting), .drops(drops), .in_err(in_err), .pts_now(pts_now), .iraddr(iraddr),
		.idx_q(idx_q), .irq(irq));

	// ---- colour converter and input-frame writer (clk_px -> clk_ps)
	wire [3:0] cfg_px;
	sync_bits #(4) scfg (.clk(clk_px), .d({half, csc_cfg}), .q(cfg_px));
	wire       y_valid, c_valid, sof, eol;
	wire [7:0] y, cb, cr;
	wire [3:0] row;
	fes_csc csc (.clk(clk_px), .de(de), .vs(vs), .rgb(vtap[23:0]), .cfg(cfg_px[2:0]), .half(cfg_px[3]),
		.h_active(h_active), .v_active(v_active), .y_valid(y_valid), .y(y), .c_valid(c_valid),
		.cb(cb), .cr(cr), .sof(sof), .eol(eol), .row(row));
	wire        rel_tog, rdy_tog;
	wire [1:0]  rel_buf, rdy_buf;
	wire [32:0] rdy_pts;
	wire [31:0] i_awaddr;
	wire [3:0]  i_awlen;
	wire        i_awvalid, i_wlast, i_wvalid;
	wire [63:0] i_wdata;
	fes_inwr inwr (.clk_px(clk_px), .y_valid(y_valid), .y(y), .c_valid(c_valid), .cb(cb), .cr(cr),
		.sof(sof), .eol(eol), .row(row), .clk(clk_ps), .base(in_base), .pts(pts_now),
		.rel_tog(rel_tog), .rel_buf(rel_buf), .rdy_tog(rdy_tog), .rdy_buf(rdy_buf), .rdy_pts(rdy_pts),
		.drops(drops), .err(in_err), .awaddr(i_awaddr), .awlen(i_awlen), .awvalid(i_awvalid),
		.awready(hp[138]), .wdata(i_wdata), .wlast(i_wlast), .wvalid(i_wvalid), .wready(hp[139]),
		.bvalid(&hp[142:140]), .bresp({1'b0, &hp[145:143]}));
	wire o_px, o_ps, pad_px, pad_ps, pad_core;
	// the px-domain pin of the stand-in: the detected mode's remaining fields (as the old sink)
	fes_xor #(.W(30)) opx (.clk(clk_px), .d({vmode[52:50], vmode[37:26], vmode[12:0], vtap[26], vtap[24]}),
		.q(o_px));
	fes_xor #(.W(175)) ops (.clk(clk_ps), .d({irq, g_bid, g_bresp, g_bvalid, g_awready, g_wready, g_arready,
		g_rid, g_rdata, g_rresp, g_rlast, g_rvalid, awcache, irq_en,
		i_awaddr, i_awlen, i_awvalid, i_wlast, i_wvalid, i_wdata}), .q(o_ps));

	// ---- configuration into clk_core
	localparam integer CW = 1 + 20 + 20 + 20 + 32 + 29 + 6 + 1 + 16 + 24 + 7 + 7;   // 183
	wire [CW-1:0] cfg_c;
	cdc_hold #(.W(CW), .PER_LOG2(6)) ccfg (.aclk(clk_ps),
		.d({en, ring_base, in_base, ref_base, ring_size, rd_ptr, next_qp, force_idr, idr_interval, wd_limit,
		    mb_h, mb_w}), .bclk(clk_core), .q(cfg_c));
	wire        c_en;
	wire [19:0] c_ring_base, c_in_base, c_ref_base;
	wire [31:0] c_ring_size;
	wire [28:0] c_rd_ptr;
	wire [5:0]  c_next_qp;
	wire        c_force_idr;
	wire [15:0] c_idr_interval;
	wire [23:0] c_wd_limit;
	wire [6:0]  c_mb_h, c_mb_w;
	assign {c_en, c_ring_base, c_in_base, c_ref_base, c_ring_size, c_rd_ptr, c_next_qp, c_force_idr,
	        c_idr_interval, c_wd_limit, c_mb_h, c_mb_w} = cfg_c;
	// finished input frame into clk_core
	wire rdy_s;
	sync_bits srdy (.clk(clk_core), .d(rdy_tog), .q(rdy_s));
	reg        rdy_d = 1'b0, frm_go = 1'b0;
	reg [1:0]  frm_buf = 0;
	reg [32:0] frm_pts = 0;
	always @(posedge clk_core) begin
		rdy_d  <= rdy_s;
		frm_go <= rdy_s != rdy_d;
		if (rdy_s != rdy_d) begin
			frm_buf <= rdy_buf;
			frm_pts <= rdy_pts;
		end
	end

	// ---- core side (bit maps: mode_a_draft_core)
	wire        pix_ready = core_out[0], nal_valid = core_out[1], nal_last = core_out[2];
	wire [3:0]  nal_keep = core_out[6:3];
	wire [31:0] nal_data = core_out[38:7];
	wire        rd_req_valid = core_out[39];
	wire [31:0] rd_req_addr = core_out[71:40];
	wire [5:0]  rd_req_len = core_out[77:72];
	wire        rd_ready = core_out[78], wr_req_valid = core_out[79];
	wire [31:0] wr_req_addr = core_out[111:80];
	wire [5:0]  wr_req_len = core_out[117:112];
	wire        wr_valid = core_out[118];
	wire [63:0] wr_data = core_out[183:120];
	wire        core_done = core_out[185];
	wire        core_err = |core_out[190:186];

	wire         seq_start, feed_go, feed_done;
	wire [129:0] ctl;
	wire [31:0]  feed_base, info;
	wire [32:0]  pts_l;
	wire [15:0]  idr_pic_id;
	fes_seq seq (.clk(clk_core), .rst(rst_core), .en(c_en), .next_qp(c_next_qp), .force_idr(c_force_idr),
		.idr_interval(c_idr_interval), .wd_limit(c_wd_limit), .in_base(c_in_base), .ref_base(c_ref_base),
		.mb_w(c_mb_w), .mb_h(c_mb_h), .frm_go(frm_go), .frm_buf(frm_buf), .frm_pts(frm_pts),
		.core_done(core_done), .core_err(core_err), .feed_done(feed_done), .start(seq_start), .ctl(ctl),
		.feed_base(feed_base), .feed_go(feed_go), .pts_l(pts_l), .info(info), .idr_pic_id(idr_pic_id),
		.abort_tog(abort_tog), .start_tog(start_tog), .rel_tog(rel_tog), .rel_buf(rel_buf));

	// feeder and its read master (input frames)
	wire        f_rq_valid, f_rq_ready, f_d_valid, f_d_ready, f_err;
	wire [31:0] f_rq_addr, f_araddr;
	wire [63:0] f_d_data;
	wire [3:0]  f_arlen;
	wire        f_arvalid, f_rready;
	wire        pix_valid, pix_sof, pix_eol;
	wire [31:0] pix_data;
	fes_feeder feed (.clk(clk_core), .rst(rst_core), .mb_width(c_mb_w), .mb_height(c_mb_h), .base(feed_base),
		.go(feed_go), .done(feed_done), .rq_valid(f_rq_valid), .rq_ready(f_rq_ready), .rq_addr(f_rq_addr),
		.d_valid(f_d_valid), .d_ready(f_d_ready), .d_data(f_d_data), .pix_valid(pix_valid),
		.pix_ready(pix_ready), .pix_data(pix_data), .pix_sof(pix_sof), .pix_eol(pix_eol));
	fes_axi_rdm frd (.clk(clk_core), .rst(rst_core), .req_valid(f_rq_valid), .req_ready(f_rq_ready),
		.req_addr(f_rq_addr), .req_len(6'd47), .d_valid(f_d_valid), .d_ready(f_d_ready), .d_data(f_d_data),
		.d_last(), .err(f_err), .araddr(f_araddr), .arlen(f_arlen), .arvalid(f_arvalid), .arready(hc[0]),
		.rvalid(hc[1]), .rready(f_rready), .rdata(hc[65:2]), .rresp({1'b0, &hc[68:66]}));

	// reference store: read and write masters
	wire        r_req_ready, r_d_valid, r_d_last, r_err, r_arvalid, r_rready;
	wire [63:0] r_d_data;
	wire [31:0] r_araddr, w_awaddr;
	wire [3:0]  r_arlen, w_awlen;
	wire        w_req_ready, w_s_ready, w_err, w_awvalid, w_wlast, w_wvalid;
	wire [63:0] w_wdata;
	fes_axi_rdm rrd (.clk(clk_core), .rst(rst_core), .req_valid(rd_req_valid), .req_ready(r_req_ready),
		.req_addr(rd_req_addr), .req_len(rd_req_len), .d_valid(r_d_valid), .d_ready(rd_ready),
		.d_data(r_d_data), .d_last(r_d_last), .err(r_err), .araddr(r_araddr), .arlen(r_arlen),
		.arvalid(r_arvalid), .arready(hc[69]), .rvalid(hc[70]), .rready(r_rready), .rdata(hc[134:71]),
		.rresp({1'b0, &hc[137:135]}));
	fes_axi_wrm rwr (.clk(clk_core), .rst(rst_core), .req_valid(wr_req_valid), .req_ready(w_req_ready),
		.req_addr(wr_req_addr), .req_len(wr_req_len), .s_valid(wr_valid), .s_ready(w_s_ready),
		.s_data(wr_data), .err(w_err), .idle(), .awaddr(w_awaddr), .awlen(w_awlen), .awvalid(w_awvalid),
		.awready(hc[138]), .wdata(w_wdata), .wlast(w_wlast), .wvalid(w_wvalid), .wready(hc[139]),
		.bvalid(&hc[142:140]), .bresp({1'b0, &hc[145:143]}));

	// NAL writer, its write master and the index RAM
	wire        nal_ready, iw, n_rq_valid, n_rq_ready, n_s_valid, n_s_ready, n_idle, n_err;
	wire [8:0]  iaddr;
	wire [31:0] idata, n_rq_addr, n_awaddr;
	wire [5:0]  n_rq_len;
	wire [63:0] n_s_data, n_wdata;
	wire [3:0]  n_awlen;
	wire        n_awvalid, n_wlast, n_wvalid;
	fes_nalwr nal (.clk(clk_core), .rst(rst_core), .nal_valid(nal_valid), .nal_ready(nal_ready),
		.nal_data(nal_data), .nal_keep(nal_keep), .nal_last(nal_last), .ring_base(c_ring_base),
		.ring_size(c_ring_size), .rd_ptr({c_rd_ptr, 3'd0}), .pts(pts_l), .info(info),
		.idr_pic_id(idr_pic_id), .st_bits(core_out[222:191]), .st_cycles(core_out[254:223]),
		.st_counts(core_out[302:271]), .st_mbcyc(core_out[326:303]), .iw(iw), .iaddr(iaddr),
		.idata(idata), .push_tog(push_tog), .waiting(waiting), .rq_valid(n_rq_valid),
		.rq_ready(n_rq_ready), .rq_addr(n_rq_addr), .rq_len(n_rq_len), .s_valid(n_s_valid),
		.s_ready(n_s_ready), .s_data(n_s_data), .wr_idle(n_idle));
	fes_axi_wrm nwr (.clk(clk_core), .rst(rst_core), .req_valid(n_rq_valid), .req_ready(n_rq_ready),
		.req_addr(n_rq_addr), .req_len(n_rq_len), .s_valid(n_s_valid), .s_ready(n_s_ready),
		.s_data(n_s_data), .err(n_err), .idle(n_idle), .awaddr(n_awaddr), .awlen(n_awlen),
		.awvalid(n_awvalid), .awready(hc[146]), .wdata(n_wdata), .wlast(n_wlast), .wvalid(n_wvalid),
		.wready(hc[147]), .bvalid(&hc[150:148]), .bresp({1'b0, &hc[153:151]}));
	// index RAM: 32 entries x 16 words, written in clk_core, read in clk_ps
	reg [31:0] idx [0:511];
	reg [31:0] idx_r = 0;
`ifndef SYNTHESIS
	integer ii;
	initial for (ii = 0; ii < 512; ii = ii + 1) idx[ii] = 0;
`endif
	always @(posedge clk_core)
		if (iw) idx[iaddr] <= idata;
	always @(posedge clk_ps)
		idx_r <= idx[iraddr];
	assign idx_q = idx_r;

	assign core_in = {ctl, w_s_ready, w_req_ready, r_d_last, r_d_data, r_d_valid, r_req_ready, nal_ready,
	                  pix_eol, pix_sof, pix_data, pix_valid};

	// ---- the core-clock pins of the stand-in
	wire [3:0] oc;
	fes_xor #(.W(48)) oc0 (.clk(clk_core), .d({seq_start, f_err, r_err, w_err, n_err, f_araddr, f_arlen,
		f_arvalid, f_rready, r_arvalid, r_rready, w_awvalid, w_wlast, w_wvalid}), .q(oc[0]));
	fes_xor #(.W(36)) oc1 (.clk(clk_core), .d({r_araddr, r_arlen}), .q(oc[1]));
	fes_xor #(.W(100)) oc2 (.clk(clk_core), .d({w_awaddr, w_awlen, w_wdata}), .q(oc[2]));
	fes_xor #(.W(103)) oc3 (.clk(clk_core), .d({n_awaddr, n_awlen, n_awvalid, n_wlast, n_wvalid, n_wdata}),
		.q(oc[3]));

	// ---- allowance filler, per clock domain (LUTs: 144 + 180 + 232, and as many flops)
	generate if (PAD) begin : pad
		fes_pad #(.W(48), .D(3)) ppx (.clk(clk_px), .d({y, cb, cr, vtap[23:0]}), .q(pad_px));
		fes_pad #(.W(45), .D(4)) pps (.clk(clk_ps), .d({hp[191:179], i_wdata[31:0]}), .q(pad_ps));
		fes_pad #(.W(58), .D(4)) pco (.clk(clk_core), .d({hc[191:154], pix_data[19:0]}), .q(pad_core));
	end else begin : nopad
		assign {pad_px, pad_ps, pad_core} = 3'd0;
	end endgenerate
	assign obs_px   = o_px ^ pad_px;
	assign obs_ps   = o_ps ^ pad_ps;
	assign obs_core = ^oc ^ pad_core;
endmodule
`default_nettype wire
