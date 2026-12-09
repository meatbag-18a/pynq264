// hardh264 intra-only encoder core: Verilog port of the glue in
// vendor/hardh264/src/h264topskeleton.vhd (Copyright (c) 2008 Zexia Access
// Ltd, BSD-style licence), instantiating the vendored VHDL leaf entities
// unchanged.
//
// Differences from the upstream skeleton:
//   * ALIGN_VALID is an input. Upstream never drives it, so the end-of-slice
//     stop bit / byte alignment is never emitted and TOBYTES_DONE never fires.
//   * The reconstruction feedback (RECON_*) is brought out, for checking and
//     later for the reference-frame store.
//   * Top-row memories are sized for MBX_BITS bits of macroblock x
//     (default 7: 128 MBs = 2048 pixels wide), not IMGWIDTH entries.
//   * h264header CMODE is tied to 2'b00 (DC), as upstream: intra8x8cc
//     always predicts DC and never drives its CMODEO port.
//   * Chroma blocks are tagged for the quantiser/dequantiser CHROMA ports
//     (chroma QP mapping, HH-3 in docs/vendor-bugs.md; fork ports).
//   * dctransform is also reset by NEWLINE (HH-2 hardening; the cause of
//     HH-2 was the input feeder, see docs/vendor-bugs.md).
//
// Generic overrides: the VHDL entities are elaborated once per generic set by
// the yosys script (rtl/h264/hardh264.ys) and renamed:
//   h264dctransform_together = h264dctransform with TOGETHER => 1
//   h264dequantise_la2       = h264dequantise  with LASTADVANCE => 2
//
// Clocks: CLK2 = 2 x CLK, rising edges aligned. CLK runs CAVLC/header/
// tobytes, CLK2 the prediction/transform loop.

module h264_intra_core #(
	parameter MBX_BITS = 7
) (
	input  wire        CLK,
	input  wire        CLK2,
	// controls
	input  wire        NEWSLICE,
	input  wire        NEWLINE,
	input  wire [5:0]  QP,
	input  wire        ALIGN_VALID,	// pulse (CLK domain) after XBUFFER_DONE at end of slice
	output wire        XBUFFER_DONE,
	// luma input: 4 pixels per CLK2, MB order (see sim/hardh264)
	output wire        INTRA4X4_READYI,
	input  wire        INTRA4X4_STROBEI,
	input  wire [31:0] INTRA4X4_DATAI,
	// chroma input
	output wire        INTRA8X8CC_READYI,
	input  wire        INTRA8X8CC_STROBEI,
	input  wire [31:0] INTRA8X8CC_DATAI,
	// NAL byte output (CLK domain)
	output wire [7:0]  TOBYTES_BYTE,
	output wire        TOBYTES_STROBE,
	output wire        TOBYTES_DONE,
	// reconstruction (CLK2 domain): 4 pixels per strobe
	output wire        RECON_FBSTROBE,	// luma
	output wire        RECON_FBCSTROBE,	// chroma
	output wire [31:0] RECON_FEEDB
);
	localparam TOPW = MBX_BITS + 2;		// {mbx, xx}
	localparam NINW = MBX_BITS + 3;		// {mbx, nx}

	// intra4x4
	wire [31:0] intra4x4_TOPI;
	wire [3:0]  intra4x4_TOPMI;
	wire        intra4x4_STROBEO;
	wire        intra4x4_READYO;
	wire [35:0] intra4x4_DATAO;
	wire [31:0] intra4x4_BASEO;
	wire        intra4x4_MSTROBEO;
	wire [3:0]  intra4x4_MODEO;
	wire        intra4x4_PMODEO;
	wire [2:0]  intra4x4_RMODEO;
	wire [1:0]  intra4x4_XXO;
	wire        intra4x4_XXINC;
	wire        intra4x4_CHREADY;
	// intra8x8cc
	wire [31:0] intra8x8cc_TOPI;
	wire        intra8x8cc_STROBEO;
	wire [35:0] intra8x8cc_DATAO;
	wire [31:0] intra8x8cc_BASEO;
	wire        intra8x8cc_DCSTROBEO;
	wire [15:0] intra8x8cc_DCDATAO;
	wire [1:0]  intra8x8cc_CMODEO;
	wire [1:0]  intra8x8cc_XXO;
	wire        intra8x8cc_XXC;
	wire        intra8x8cc_XXINC;
	// header
	wire [19:0] header_VE;
	wire [4:0]  header_VL;
	wire        header_VALID;
	// transform loop
	wire        coretransform_READY;
	wire        coretransform_VALID;
	wire [13:0] coretransform_YNOUT;
	wire        dctransform_VALID;
	wire [15:0] dctransform_YYOUT;
	wire        quantise_VALID;
	wire [11:0] quantise_ZOUT;
	wire        quantise_DCCO;
	wire        dequantise_LAST;
	wire        dequantise_VALID;
	wire [15:0] dequantise_WOUT;
	wire        invdctransform_VALID;
	wire [15:0] invdctransform_YYOUT;
	wire        invtransform_VALID;
	wire [39:0] invtransform_XOUT;
	// buffer / cavlc / tobytes
	wire        xbuffer_NLOAD;
	wire [2:0]  xbuffer_NX;
	wire [2:0]  xbuffer_NY;
	wire [1:0]  xbuffer_NV;
	wire        xbuffer_NXINC;
	wire        xbuffer_READYI;
	wire        xbuffer_CCIN;
	wire        cavlc_ENABLE;
	wire        cavlc_READY;
	wire [11:0] cavlc_VIN;
	wire [4:0]  cavlc_NIN;
	wire [24:0] cavlc_VE;
	wire [4:0]  cavlc_VL;
	wire        cavlc_VALID;
	wire [2:0]  cavlc_XSTATE;
	wire [4:0]  cavlc_NOUT;
	wire        tobytes_READY;
	wire [24:0] tobytes_VE;
	wire [4:0]  tobytes_VL;
	wire        tobytes_VALID;

	h264intra4x4 intra4x4 (
		.CLK(CLK2),
		.NEWSLICE(NEWSLICE), .NEWLINE(NEWLINE),
		.STROBEI(INTRA4X4_STROBEI), .DATAI(INTRA4X4_DATAI), .READYI(INTRA4X4_READYI),
		.TOPI(intra4x4_TOPI), .TOPMI(intra4x4_TOPMI),
		.XXO(intra4x4_XXO), .XXINC(intra4x4_XXINC),
		.FEEDBI(RECON_FEEDB[31:24]), .FBSTROBE(RECON_FBSTROBE),
		.STROBEO(intra4x4_STROBEO), .DATAO(intra4x4_DATAO), .BASEO(intra4x4_BASEO),
		.READYO(intra4x4_READYO),
		.MSTROBEO(intra4x4_MSTROBEO), .MODEO(intra4x4_MODEO),
		.PMODEO(intra4x4_PMODEO), .RMODEO(intra4x4_RMODEO),
		.CHREADY(intra4x4_CHREADY)
	);
	assign intra4x4_READYO = coretransform_READY & xbuffer_READYI;

	h264intra8x8cc intra8x8cc (
		.CLK2(CLK2),
		.NEWSLICE(NEWSLICE), .NEWLINE(NEWLINE),
		.STROBEI(INTRA8X8CC_STROBEI), .DATAI(INTRA8X8CC_DATAI), .READYI(INTRA8X8CC_READYI),
		.TOPI(intra8x8cc_TOPI),
		.XXO(intra8x8cc_XXO), .XXC(intra8x8cc_XXC), .XXINC(intra8x8cc_XXINC),
		.FEEDBI(RECON_FEEDB[31:24]), .FBSTROBE(RECON_FBCSTROBE),
		.STROBEO(intra8x8cc_STROBEO), .DATAO(intra8x8cc_DATAO), .BASEO(intra8x8cc_BASEO),
		.READYO(intra4x4_CHREADY),
		.DCSTROBEO(intra8x8cc_DCSTROBEO), .DCDATAO(intra8x8cc_DCDATAO),
		.CMODEO(intra8x8cc_CMODEO)
	);

	h264header header (
		.CLK(CLK),
		.NEWSLICE(NEWSLICE), .LASTSLICE(1'b1),
		.SINTRA(1'b1), .MINTRA(1'b1),
		.LSTROBE(intra4x4_STROBEO), .CSTROBE(intra4x4_STROBEO),
		.QP(QP),
		.PMODE(intra4x4_PMODEO), .RMODE(intra4x4_RMODEO), .CMODE(2'b00),
		.PTYPE(2'b00), .PSUBTYPE(2'b00), .MVDX(12'd0), .MVDY(12'd0),
		.VE(header_VE), .VL(header_VL), .VALID(header_VALID)
	);

	wire        coretransform_ENABLE = intra4x4_STROBEO | intra8x8cc_STROBEO;
	wire [35:0] coretransform_XXIN = intra4x4_STROBEO ? intra4x4_DATAO : intra8x8cc_DATAO;
	wire        recon_BSTROBEI = intra4x4_STROBEO | intra8x8cc_STROBEO;
	wire [31:0] recon_BASEI = intra4x4_STROBEO ? intra4x4_BASEO : intra8x8cc_BASEO;

	h264coretransform coretransform (
		.CLK(CLK2), .READY(coretransform_READY), .ENABLE(coretransform_ENABLE),
		.XXIN(coretransform_XXIN), .VALID(coretransform_VALID), .YNOUT(coretransform_YNOUT)
	);

	h264dctransform_together dctransform (
		// HH-2 hardening: also reset at NEWLINE (pipeline drained), so a 2x2
		// left by a chroma MB aborted by NEWLINE cannot start a stray burst
		.CLK2(CLK2), .RESET(NEWSLICE | NEWLINE),
		.ENABLE(intra8x8cc_DCSTROBEO), .XXIN(intra8x8cc_DCDATAO),
		.VALID(dctransform_VALID), .YYOUT(dctransform_YYOUT),
		.READYO(intra4x4_CHREADY & ~coretransform_VALID)
	);

	// HH-3: chroma blocks are quantised with QPc (Table 8-15). Each
	// coretransform block is tagged luma/chroma at its first input row
	// (4 rows in) and the tag is used for its 16 output coefficients
	// (reverse zigzag); the quantiser carries it on to the dequantiser
	// (CHROMAO). The chroma DC path (DCCI) is chroma by definition.
	// Up to 4 blocks in flight (coretransform latency is 8..23 cycles).
	reg  [1:0] ct_in_cnt = 2'd0;	// rows of the block being input
	reg  [3:0] ct_out_cnt = 4'd0;	// coefficients of the block being output
	reg  [3:0] ct_tag = 4'd0;	// tag FIFO
	reg  [2:0] ct_wp = 3'd0, ct_rp = 3'd0;	// 3 bits: count, not only index
	always @(posedge CLK2) begin
		if (coretransform_ENABLE) begin
			ct_in_cnt <= ct_in_cnt + 2'd1;
			if (ct_in_cnt == 2'd0) begin
				ct_tag[ct_wp[1:0]] <= intra8x8cc_STROBEO;
				ct_wp <= ct_wp + 3'd1;
			end
		end
		if (coretransform_VALID) begin
			ct_out_cnt <= ct_out_cnt + 4'd1;
			if (ct_out_cnt == 4'd15)
				ct_rp <= ct_rp + 3'd1;
		end
	end
	wire        quantise_CHROMA = coretransform_VALID & ct_tag[ct_rp[1:0]];
	wire        quantise_CHROMAO;

	wire        quantise_ENABLE = coretransform_VALID | dctransform_VALID;
	wire [15:0] quantise_YNIN = coretransform_VALID ? {{2{coretransform_YNOUT[13]}}, coretransform_YNOUT}
	                                                : dctransform_YYOUT;
	h264quantise quantise (
		.CLK(CLK2), .ENABLE(quantise_ENABLE), .QP(QP), .DCCI(dctransform_VALID), .CHROMA(quantise_CHROMA),
		.YNIN(quantise_YNIN), .ZOUT(quantise_ZOUT), .DCCO(quantise_DCCO), .CHROMAO(quantise_CHROMAO),
		.VALID(quantise_VALID)
	);

	wire [15:0] quantise_ZOUT16 = {{4{quantise_ZOUT[11]}}, quantise_ZOUT};
	h264dctransform invdctransform (
		.CLK2(CLK2), .RESET(NEWSLICE),
		.ENABLE(quantise_VALID & quantise_DCCO), .XXIN(quantise_ZOUT16),
		.VALID(invdctransform_VALID), .YYOUT(invdctransform_YYOUT),
		.READYO(dequantise_LAST & xbuffer_CCIN)
	);

	h264dequantise_la2 dequantise (
		.CLK(CLK2), .ENABLE(quantise_VALID & ~quantise_DCCO), .QP(QP),
		.ZIN(invdctransform_VALID ? invdctransform_YYOUT : quantise_ZOUT16),
		.DCCI(invdctransform_VALID), .CHROMA(quantise_CHROMAO), .LAST(dequantise_LAST),
		.WOUT(dequantise_WOUT), .VALID(dequantise_VALID)
	);

	h264invtransform invtransform (
		.CLK(CLK2), .ENABLE(dequantise_VALID), .WIN(dequantise_WOUT),
		.VALID(invtransform_VALID), .XOUT(invtransform_XOUT)
	);

	h264recon recon (
		.CLK2(CLK2), .NEWSLICE(NEWSLICE),
		.STROBEI(invtransform_VALID), .DATAI(invtransform_XOUT),
		.BSTROBEI(recon_BSTROBEI), .BCHROMAI(intra8x8cc_STROBEO), .BASEI(recon_BASEI),
		.STROBEO(RECON_FBSTROBE), .CSTROBEO(RECON_FBCSTROBE), .DATAO(RECON_FEEDB)
	);

	h264buffer xbuffer (
		.CLK(CLK2), .NEWSLICE(NEWSLICE), .NEWLINE(NEWLINE),
		.VALIDI(quantise_VALID), .ZIN(quantise_ZOUT), .READYI(xbuffer_READYI),
		.CCIN(xbuffer_CCIN), .DONE(XBUFFER_DONE),
		.VOUT(cavlc_VIN), .VALIDO(cavlc_ENABLE),
		.NLOAD(xbuffer_NLOAD), .NX(xbuffer_NX), .NY(xbuffer_NY), .NV(xbuffer_NV),
		.NXINC(xbuffer_NXINC),
		.READYO(cavlc_READY), .TREADYO(tobytes_READY), .HVALID(header_VALID)
	);

	h264cavlc cavlc (
		.CLK(CLK), .CLK2(CLK2),
		.ENABLE(cavlc_ENABLE), .READY(cavlc_READY),
		.VIN(cavlc_VIN), .NIN(cavlc_NIN), .SIN(1'b0),
		.VE(cavlc_VE), .VL(cavlc_VL), .VALID(cavlc_VALID),
		.XSTATE(cavlc_XSTATE), .NOUT(cavlc_NOUT)
	);

	h264tobytes tobytes (
		.CLK(CLK), .VALID(tobytes_VALID), .READY(tobytes_READY),
		.VE(tobytes_VE), .VL(tobytes_VL),
		.BYTE(TOBYTES_BYTE), .STROBE(TOBYTES_STROBE), .DONE(TOBYTES_DONE)
	);
	assign tobytes_VE = header_VALID ? {5'b0, header_VE} :
	                    cavlc_VALID  ? cavlc_VE : 25'h0030080;	// align+done pattern
	assign tobytes_VL = header_VALID ? header_VL :
	                    cavlc_VALID  ? cavlc_VL : 5'd8;	// 1 + 7 for align
	assign tobytes_VALID = header_VALID | ALIGN_VALID | cavlc_VALID;

	// CAVLC nC context: left (8 entries) and top (8 per MB) total-coeff counts.
	reg [4:0] ninleft [0:7];
	reg [4:0] nintop  [0:(1<<NINW)-1];
	reg [4:0] ninl, nint;
	reg [MBX_BITS-1:0] ninx;
	wire [NINW-1:0] nin_idx = {ninx, xbuffer_NX};
	always @(posedge CLK2) begin
		if (xbuffer_NLOAD) begin
			ninleft[xbuffer_NY] <= cavlc_NOUT;
			nintop[nin_idx] <= cavlc_NOUT;
		end else begin
			ninl <= ninleft[xbuffer_NY];
			nint <= nintop[nin_idx];
		end
		if (NEWLINE)
			ninx <= 0;
		else if (xbuffer_NXINC)
			ninx <= ninx + 1'b1;
	end
	wire [5:0] ninsum = {1'b0, ninl} + {1'b0, nint} + 6'd1;
	assign cavlc_NIN = (xbuffer_NV == 2'd1) ? ninl :
	                   (xbuffer_NV == 2'd2) ? nint :
	                   (xbuffer_NV == 2'd3) ? ninsum[5:1] : 5'd0;

	// Top-row pixels (4 per word) and intra modes, read asynchronously as
	// upstream does (TOPI must be valid one cycle after XXO changes).
	reg [31:0] toppix   [0:(1<<TOPW)-1];
	reg [31:0] toppixcc [0:(1<<TOPW)-1];
	reg [3:0]  topmode  [0:(1<<TOPW)-1];
	reg [MBX_BITS-1:0] mbx, mbxcc;
	wire [TOPW-1:0] top_idx   = {mbx, intra4x4_XXO};
	wire [TOPW-1:0] topcc_idx = {mbxcc, intra8x8cc_XXO};
	assign intra4x4_TOPI   = toppix[top_idx];
	assign intra4x4_TOPMI  = topmode[top_idx];
	assign intra8x8cc_TOPI = toppixcc[topcc_idx];
	always @(posedge CLK2) begin
		if (RECON_FBSTROBE)
			toppix[top_idx] <= RECON_FEEDB;
		if (intra4x4_MSTROBEO)
			topmode[top_idx] <= intra4x4_MODEO;
		if (NEWLINE)
			mbx <= 0;
		else if (intra4x4_XXINC)
			mbx <= mbx + 1'b1;
		if (RECON_FBCSTROBE)
			toppixcc[topcc_idx] <= RECON_FEEDB;
		if (NEWLINE)
			mbxcc <= 0;
		else if (intra8x8cc_XXINC)
			mbxcc <= mbxcc + 1'b1;
	end

	integer i;
	initial begin
		// upstream initialises these signals to zero; the first MB row never
		// uses them for prediction, but keep simulation X-free.
		for (i = 0; i < (1<<TOPW); i = i + 1) begin
			toppix[i] = 0; toppixcc[i] = 0; topmode[i] = 0;
		end
		for (i = 0; i < (1<<NINW); i = i + 1) nintop[i] = 0;
		for (i = 0; i < 8; i = i + 1) ninleft[i] = 0;
		ninl = 0; nint = 0; ninx = 0; mbx = 0; mbxcc = 0;
	end
endmodule
