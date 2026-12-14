// EDID proxy (Phase 3 option): reads the monitor's EDID on HDMI OUT's DDC
// (ddc_master, 100 kHz, E-DDC segment pointer for blocks >= 2), filters it
// to what the design supports and serves the result through edid_i2c
// (EXT = 1) on HDMI IN. Falls back to the fixed edid.hex (edid_i2c's ROM)
// when there is no monitor, a NAK or timeout, a bad checksum or header, or
// an unparseable CEA block. System clock domain (125 MHz); nothing here
// touches the TMDS path.
//
// Acquisition (after reset, on every debounced change of the sink HPD
// level -- either polarity -- and on `rescan`): read block 0, then
// extension blocks 1..min(N, 3) until the first CEA-861 block (tag 02);
// each block is one transaction: [START 60 seg] START A0 off Sr A1 + 128
// reads + STOP; block 0 is preceded by a bus clear (9 clocks + STOP).
// Up to ATTEMPTS tries RETRY_GAP apart; then the fallback. Bytes go into
// `raw` (256 x 8: base, CEA).
//
// Filter (sim/hdmi/edid_tools.py proxy_model is the bit-exact reference):
//  pass 0  scan the DTDs (base slots, CEA DTDs): supported = pixel clock
//          15-148.5 MHz, <= 1920x1080, progressive; the best supported
//          one (largest H, then V, then pixel clock) is kept for slot 1.
//  CEA     data blocks: SVDs filtered to the VIC_KEEP set; LPCM SADs merged
//          into one 2-ch SAD (32/44.1/48, 16/20/24 as given, + basic
//          audio); HDMI VSDB kept with deep colour / Y444 cleared, max
//          TMDS <= 165 MHz, HDMI_Video_present cleared and the HDMI VICs/3D
//          fields cut; speaker allocation = FL/FR; VCDB with QS = 1,
//          QY = 0 (added if missing and it fits); everything else dropped
//          (other VSDBs incl. HF-VSDB, 4:2:0 blocks, colorimetry, HDR,
//          VFPDB, compressed audio). YCbCr 4:4:4/4:2:2 flags cleared,
//          revision 3, supported DTDs copied while they fit.
//  base    standard timings over 1080 lines / 1920 / 60 Hz dropped
//          (<= 85 Hz up to 1152 wide kept); slot 1 = the monitor's own DTD
//          if supported, else the best supported DTD (its old slot becomes
//          a dummy), else a builtin 1080p60/720p60/640x480 DTD (by the
//          SVDs and standard timings); other unsupported DTDs -> dummy;
//          range limits: max pixel clock <= 150 MHz, GTF2/CVT data -> range
//          only; EDID 1.4 digital: 8 bpc, RGB 4:4:4 only; name, serial and
//          other descriptors unchanged; extension count 1 or 0.
//  commit  copy into the inactive half of `serve` (2 x 256), checksums
//          recomputed, Fletcher-32 of the result.
// The served EDID changes (bank flip, or to/from the fallback) only while
// the source HPD (src_hpd) is low and edid_i2c is idle, so the source never
// reads a half-written EDID. `hold` is high from the trigger until the new
// EDID is in place (keep the source HPD low meanwhile); `replug` pulses if
// a change waits with the source HPD high (re-sent every REPLUG_GAP).
module edid_proxy #(
	parameter integer QUARTER     = 313,         // ddc_master quarter bit (100 kHz)
	parameter integer STRETCH_MAX = 1250000,     // 10 ms clock stretching
	parameter integer TICK        = 125000,      // clocks per timer tick (1 ms)
	parameter integer DEBOUNCE    = 20,          // ticks: sink HPD stable
	parameter integer RETRY_GAP   = 100,         // ticks between attempts
	parameter integer ATTEMPTS    = 3,
	parameter integer BUSY_MAX    = 50,          // ticks: edid_i2c busy with no byte read = stuck
	parameter integer REPLUG_GAP  = 1000         // ticks between replug requests
) (
	input  wire        clk,
	input  wire        rst,
	input  wire        sink_hpd,       // HDMI OUT HPD, synchronised (any polarity)
	input  wire        rescan,         // pulse: re-read the monitor
	input  wire        src_hpd,        // HDMI IN HPD as driven to the source
	// edid_i2c (EXT = 1)
	input  wire [7:0]  i2c_addr,
	input  wire        i2c_busy,
	output reg         ext_en,
	output reg  [7:0]  ext_data,
	// HDMI OUT DDC pads (open drain)
	input  wire        scl_in,
	input  wire        sda_in,
	output wire        scl_low,
	output wire        sda_low,
	output wire        hold,
	output reg         replug,
	output reg         changed,
	output wire [31:0] status
);
	localparam [16:0] TCK_W = TICK - 1;
	localparam [9:0]  DEB_W = DEBOUNCE;
	localparam [9:0]  GAP_W = RETRY_GAP;
	localparam [9:0]  BSY_W = BUSY_MAX;
	localparam [9:0]  RPL_W = REPLUG_GAP;
	localparam [1:0]  ATT_W = ATTEMPTS - 1;

	localparam [3:0] E_OK = 0, E_NAK = 1, E_TMO = 2, E_CSUM = 3, E_HDR = 4, E_XSUM = 5, E_UNP = 6, E_NONE = 15;

	// VICs kept (edid_tools.VIC_KEEP), bit v set
	localparam [127:0] VIC_KEEP = (128'd1 << 1) | (128'd1 << 2) | (128'd1 << 3) | (128'd1 << 4) |
		(128'd1 << 14) | (128'd1 << 15) | (128'd1 << 16) | (128'd1 << 17) | (128'd1 << 18) | (128'd1 << 19) |
		(128'd1 << 29) | (128'd1 << 30) | (128'd1 << 31) | (128'd1 << 32) | (128'd1 << 33) | (128'd1 << 34) |
		(128'd1 << 60) | (128'd1 << 61) | (128'd1 << 62) | (128'd1 << 65) | (128'd1 << 66) | (128'd1 << 67) |
		(128'd1 << 68) | (128'd1 << 69) | (128'd1 << 72) | (128'd1 << 73) | (128'd1 << 74) | (128'd1 << 75) |
		(128'd1 << 76) | (128'd1 << 79) | (128'd1 << 80) | (128'd1 << 81) | (128'd1 << 82) | (128'd1 << 83);

	// ---------------- DDC master
	reg        m_go = 1'b0;
	reg  [1:0] m_cmd = 2'd0;
	reg  [7:0] m_wd = 8'd0;
	reg        m_ack = 1'b0;
	wire       m_busy, m_done, m_nack, m_tmo;
	wire [7:0] m_rdata;
	ddc_master #(.QUARTER(QUARTER), .STRETCH_MAX(STRETCH_MAX)) ddc (.clk(clk), .rst(rst), .go(m_go),
		.cmd(m_cmd), .wdata(m_wd), .rd_ack(m_ack), .busy(m_busy), .done(m_done), .rdata(m_rdata),
		.nack(m_nack), .tmo(m_tmo), .scl_in(scl_in), .sda_in(sda_in), .scl_low(scl_low), .sda_low(sda_low));

	// ---------------- timer tick
	reg [16:0] pre = 0;
	reg        tk = 1'b0;
	always @(posedge clk) begin
		tk  <= (pre == 0);
		pre <= (pre == 0) ? TCK_W : pre - 17'd1;
	end

	// ---------------- sink HPD debounce: an event after reset once stable, then on every change
	reg [9:0]  dbc = 0;
	reg hpd_last = 1'b0, hpd_db = 1'b0, db_valid = 1'b0, db_evt = 1'b0;
	always @(posedge clk) begin
		db_evt   <= 1'b0;
		hpd_last <= sink_hpd;
		if (rst) begin
			dbc <= 0; db_valid <= 1'b0;
		end else if (sink_hpd != hpd_last) dbc <= 0;
		else if (dbc != DEB_W) begin if (tk) dbc <= dbc + 10'd1; end
		else if (!db_valid || hpd_db != sink_hpd) begin
			hpd_db <= sink_hpd; db_valid <= 1'b1; db_evt <= 1'b1;
		end
	end

	// ---------------- memories
	// raw: monitor bytes (0-127 base, 128-255 CEA block); single port, async read
	reg  [7:0] raw [0:255];
	reg  [7:0] ra = 0, rwd = 0;
	reg        rwe = 1'b0;
	always @(posedge clk) if (rwe) raw[ra] <= rwd;
	// registered read (timing): the filter FSM stalls one clock (rwait) after
	// every read address it sets, so rd is raw[ra] whenever it is used
	reg  [7:0] rd = 0;
	always @(posedge clk) rd <= raw[ra];
	reg        rwait = 1'b0;
	// outm: the filtered EDID being built; registered read (timing: the commit loop's
	// LUTRAM read -> checksum/Fletcher adders missed sysclk in hdmi_capture_top), the
	// commit sets the address one byte ahead
	reg  [7:0] outm [0:255];
	reg  [7:0] oa = 0, owd = 0;
	reg        owe = 1'b0;
	always @(posedge clk) if (owe) outm[oa] <= owd;
	reg  [7:0] od = 0;
	always @(posedge clk) od <= outm[oa];
	// serve: 2 x 256 bytes, written by the commit, read by edid_i2c
	reg  [7:0] serve [0:511];
	reg  [8:0] swa = 0;
	reg  [7:0] swd = 0;
	reg        swe = 1'b0;
	reg        bank = 1'b0;
	always @(posedge clk) if (swe) serve[swa] <= swd;
	always @(posedge clk) ext_data <= serve[{bank, i2c_addr}];

	// ---------------- main FSM
	localparam [4:0] M_IDLE = 0, M_GAP = 1, M_BLK = 2, M_CHK = 3, M_FAIL = 4, M_UNP = 5,
		M_P0 = 6, M_P0E = 7, M_CH = 8, M_CPRE = 9, M_CPL = 10, M_CEND = 11, M_CAUD = 12, M_CVC = 13,
		M_CDTD = 14, M_CFILL = 15, M_CFIN = 16, M_B = 17, M_CM0 = 18, M_CM = 19, M_DEC = 20, M_PEND = 21,
		M_CM1 = 22, M_CMH = 23;
	localparam [2:0] K_AUD = 0, K_SVD = 1, K_SPK = 2, K_VS = 3, K_VC = 4;
	localparam [2:0] SM_COPY = 0, SM_MOVE = 1, SM_BUILTIN = 2, SM_DUMMY = 3, SM_RANGE = 4;

	// one-hot state (timing: the binary mst decode, several LUT levels deep, fed the
	// clock enables and next state of most registers here and led sysclk); mst[M_x] is
	// state M_x, the case below is parallel, an all-zero state goes to M_IDLE
	reg [23:0] mst = 24'd1 << M_IDLE;
	function [23:0] oh(input [4:0] st); oh = 24'd1 << st; endfunction
	reg        trig = 1'b0;
	reg [1:0]  ph = 0;
	reg [3:0]  pc = 0;
	reg        opp = 1'b0;
	reg [1:0]  blk = 0, att = 0;
	reg [6:0]  bc = 0;
	reg [7:0]  sum = 0;
	reg        hdr_ok = 1'b0;
	reg [3:0]  err = E_NONE;
	reg [9:0]  tmr = 0;
	reg [7:0]  nexts = 0, vminor = 0, vin = 0, xtag = 0, rev = 0, d_in = 0, f3 = 0;
	reg        has_cea = 1'b0, res_ok = 1'b0;
	// pass 0
	reg [3:0]  cnd = 0;
	reg [7:0]  ca = 0;
	reg [4:0]  j = 0;
	reg [7:0]  dr0 = 0, dr1 = 0, dr2 = 0, dr3 = 0, dr4 = 0, dr5 = 0, dr7 = 0, dr10 = 0, dr17 = 0;
	reg [3:0]  isdtd_b = 0, sup_b = 0, rng_b = 0, cvt_b = 0;
	reg [5:0]  sup_c = 0;
	reg [2:0]  ncea = 0;
	reg        best_valid = 1'b0;
	reg [39:0] best_key = 0;
	reg [7:0]  best_addr = 0;
	// CEA pass
	reg [7:0]  r = 0, w = 0, endr = 0, bel = 0, hw = 0, dstart = 0;
	reg [2:0]  tag = 0, kind = 0;
	reg [4:0]  len = 0, pi = 0, lim = 0;
	reg [1:0]  sadpos = 0;
	reg        cur = 1'b0, lpcm = 1'b0, has_vcdb = 1'b0, svd16 = 1'b0, svd4 = 1'b0, ouiok = 1'b0;
	reg [2:0]  rates = 0, depths = 0, kept = 0, k = 0;
	// base pass
	reg [6:0]  o = 0;
	reg [1:0]  s = 0;
	reg [4:0]  kk = 0;
	reg [7:0]  b1s = 0;
	reg        stdkeep = 1'b0, std1080 = 1'b0, std720 = 1'b0;
	// commit / serve
	reg [8:0]  ci = 0;
	reg [7:0]  csum = 0;
	reg [15:0] h1 = 0, h2 = 0;
	// Fletcher-16 pair over the committed bytes, pipelined (timing): cm_q = byte k one clock
	// after the commit wrote it, h1 += cm_q the clock after, h2 += h1 the clock after that
	reg [7:0]  cm_q = 0;
	reg        hv = 1'b0, hv2 = 1'b0;
	reg [31:0] newhash = 0, cur_hash = 0;
	reg        pend_ext = 1'b0;
	reg [9:0]  bz = 0;                 // edid_i2c busy without progress
	reg [7:0]  i2c_addr_d = 0;
	reg [9:0]  rp_t = 0;
	reg [7:0]  acq_cnt = 0, chg_cnt = 0;
	reg        moved_f = 1'b0, builtin_f = 1'b0;
	initial begin ext_en = 1'b0; ext_data = 8'd0; replug = 1'b0; changed = 1'b0; end

	// block-read program
	wire [1:0] pc_cmd = (pc == 0 || pc == 10) ? 2'd3 :
	                    (pc == 1 || pc == 11 || pc == 12) ? 2'd1 :
	                    (pc == 2 || pc == 5 || pc == 8) ? 2'd0 : 2'd2;
	wire [7:0] pc_wd = (pc == 3) ? 8'h60 : (pc == 4) ? {7'd0, blk[1]} : (pc == 6) ? 8'ha0 :
	                   (pc == 7) ? {blk[0], 7'd0} : 8'ha1;
	wire [7:0] hdr_byte = (bc == 0 || bc == 7) ? 8'h00 : 8'hff;

	// pass 0 evaluation of the captured descriptor bytes
	wire [7:0]  off_j = (j == 6) ? 8'd7 : (j == 7) ? 8'd10 : (j == 8) ? 8'd17 : {3'd0, j};
	wire [15:0] e_pclk = {dr1, dr0};
	wire [11:0] e_h = {dr4[7:4], dr2};
	wire [11:0] e_v = {dr7[7:4], dr5};
	wire        e_isdtd = (e_pclk != 0);
	wire        e_sup = e_isdtd && e_pclk >= 16'd1500 && e_pclk <= 16'd14850 && e_h != 0 && e_h <= 12'd1920 &&
	                    e_v != 0 && e_v <= 12'd1080 && !dr17[7];
	wire [39:0] e_key = {e_h, e_v, e_pclk};
	wire        e_better = e_sup && (!best_valid || e_key > best_key);
	wire [7:0]  dd = (d_in == 0) ? 8'd4 : d_in;          // CEA DTD start

	// CEA payload byte transform
	wire [8:0]  be_w = {1'b0, r} + 9'd1 + {4'd0, rd[4:0]};
	// M_CH registers the header byte, its block end and the overrun test one
	// phase before acting on them (timing: RAM read -> add -> compare -> FSM
	// was the sysclk critical path; the extra clock per data block is nothing)
	reg  [7:0]  hq = 0, beq = 0;
	reg         be_over = 1'b0;
	always @(posedge clk) begin
		hq      <= rd;
		beq     <= be_w[7:0];
		be_over <= be_w > {1'b0, endr};
	end
	wire [7:0]  vic = (rd >= 8'd129 && rd <= 8'd192) ? rd - 8'd128 : rd;
	wire        vic_ok = rd != 0 && rd != 8'd128 && rd < 8'd193 && VIC_KEEP[vic[6:0]];
	reg         p_keep;
	reg  [7:0]  p_val;
	always @(*) begin
		p_keep = 1'b1; p_val = rd;
		case (kind)
		K_AUD: p_keep = 1'b0;
		K_SVD: p_keep = vic_ok;
		K_SPK: begin p_keep = (pi <= 3); p_val = (pi == 1) ? 8'h01 : 8'h00; end
		K_VC:  begin p_keep = (pi <= 2); if (pi == 2) p_val = (rd | 8'h40) & 8'h7f; end
		default: begin           // HDMI VSDB
			p_keep = (pi <= lim);
			if (pi == 6) p_val = rd & 8'h81;
			if (pi == 7) p_val = (rd == 0 || rd > 8'd33) ? 8'd33 : rd;
			if (pi == 8) p_val = rd & 8'hdf;
		end
		endcase
	end
	wire       basic = f3[6];
	wire [2:0] a_rates = rates | {3{basic}};
	wire [2:0] a_dep0 = depths | {2'd0, basic};
	wire [2:0] a_dep = (a_dep0 == 0) ? 3'd1 : a_dep0;
	wire [2:0] nat = (f3[3:0] < {1'b0, kept}) ? f3[2:0] : kept;

	// base pass helpers
	wire       v14d = vminor >= 8'd4 && vin[7];
	wire       oldasp = vminor < 8'd3;
	wire [7:0] thr = (b1s[7:6] == 2'd0) ? (oldasp ? 8'd104 : 8'd185) : (b1s[7:6] == 2'd1) ? 8'd149 :
	                 (b1s[7:6] == 2'd2) ? 8'd137 : 8'd209;
	// thr and the b1s tests registered (timing: vminor/b1s -> thr -> compare with rd -> owd
	// led sysclk). b1s is loaded in the M_B pair's ph 1 clock, then the rwait stall clock
	// loads these, and std_ok is only used in ph 2, one clock later: same values.
	reg  [7:0] thr_q = 0;
	reg        b1z_q = 1'b0, b1le_q = 1'b0;
	always @(posedge clk) begin
		thr_q  <= thr;
		b1z_q  <= b1s[5:0] == 0;
		b1le_q <= b1s[5:0] <= 6'd25;
	end
	wire       std_ok = rd != 0 && rd <= thr_q && (b1z_q || (rd <= 8'd113 && b1le_q));
	wire       moved = isdtd_b[0] && !sup_b[0] && best_valid;
	wire [7:0] slot_addr = (s == 0) ? 8'd54 : (s == 1) ? 8'd72 : (s == 2) ? 8'd90 : 8'd108;
	reg  [2:0] smode;
	always @(*) begin
		if (isdtd_b[s]) begin
			if (s == 0 && !sup_b[0]) smode = best_valid ? SM_MOVE : SM_BUILTIN;
			else if (sup_b[s] && !(moved && best_addr == slot_addr)) smode = SM_COPY;
			else smode = SM_DUMMY;
		end else smode = rng_b[s] ? SM_RANGE : SM_COPY;
	end
	// builtin preferred DTDs (edid_tools.BUILTIN): 1080p60, 720p60, 640x480p60
	wire [1:0]   bsel = (svd16 || std1080) ? 2'd0 : (svd4 || std720) ? 2'd1 : 2'd2;
	reg [7:0] bi_b;               // builtin DTD byte kk
	always @(*) begin
		case (kk)
		5'd0: bi_b = (bsel == 0) ? 8'h02 : (bsel == 1) ? 8'h01 : 8'hd5;
		5'd1: bi_b = (bsel == 0) ? 8'h3a : (bsel == 1) ? 8'h1d : 8'h09;
		5'd2: bi_b = (bsel == 0) ? 8'h80 : (bsel == 1) ? 8'h00 : 8'h80;
		5'd3: bi_b = (bsel == 0) ? 8'h18 : (bsel == 1) ? 8'h72 : 8'ha0;
		5'd4: bi_b = (bsel == 0) ? 8'h71 : (bsel == 1) ? 8'h51 : 8'h20;
		5'd5: bi_b = (bsel == 0) ? 8'h38 : (bsel == 1) ? 8'hd0 : 8'he0;
		5'd6: bi_b = (bsel == 0) ? 8'h2d : (bsel == 1) ? 8'h1e : 8'h2d;
		5'd7: bi_b = (bsel == 0) ? 8'h40 : (bsel == 1) ? 8'h20 : 8'h10;
		5'd8: bi_b = (bsel == 0) ? 8'h58 : (bsel == 1) ? 8'h6e : 8'h10;
		5'd9: bi_b = (bsel == 0) ? 8'h2c : (bsel == 1) ? 8'h28 : 8'h60;
		5'd10: bi_b = (bsel == 0) ? 8'h45 : (bsel == 1) ? 8'h55 : 8'ha2;
		5'd11: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd12: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd13: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd14: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd15: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd16: bi_b = (bsel == 0) ? 8'h00 : (bsel == 1) ? 8'h00 : 8'h00;
		5'd17: bi_b = (bsel == 0) ? 8'h1e : (bsel == 1) ? 8'h1e : 8'h18;
		default: bi_b = 8'h00;
		endcase
	end
	reg  [7:0]   slot_val;
	always @(*) begin
		slot_val = rd;
		case (smode)
		SM_BUILTIN: slot_val = bi_b;
		SM_DUMMY:   slot_val = (kk == 3) ? 8'h10 : 8'h00;
		SM_RANGE: begin
			if (kk == 9 && rd > 8'd15) slot_val = 8'd15;
			if (kk == 10 && cvt_b[s]) slot_val = 8'h01;
			if (kk >= 11 && cvt_b[s]) slot_val = (kk == 11) ? 8'h0a : 8'h20;
		end
		default: ;
		endcase
	end
	wire [7:0] cm_v = (ci[6:0] == 7'd127) ? (8'd0 - csum) : (ci[7] && !has_cea) ? 8'd0 : od;

	always @(posedge clk) begin
		m_go <= 1'b0; rwe <= 1'b0; owe <= 1'b0; swe <= 1'b0; replug <= 1'b0; changed <= 1'b0;
		hv  <= 1'b0;
		hv2 <= hv;
		if (hv)  h1 <= h1 + {8'd0, cm_q};
		if (hv2) h2 <= h2 + h1;
		if (rp_t != 0 && tk) rp_t <= rp_t - 10'd1;
		i2c_addr_d <= i2c_addr;
		if (!i2c_busy || i2c_addr != i2c_addr_d) bz <= 0;       // idle, or a read making progress
		else if (bz != BSY_W && tk) bz <= bz + 10'd1;
		if (rst) begin
			mst <= oh(M_IDLE); trig <= 1'b0; ext_en <= 1'b0; opp <= 1'b0; err <= E_NONE; rp_t <= 0;
		end else begin
			rwait <= 1'b0;
			if (!rwait) (* parallel_case *) case (1'b1)
			mst[M_IDLE]: if (trig) begin
				trig <= 1'b0; att <= 0; blk <= 0; pc <= 0; opp <= 1'b0; mst <= oh(M_BLK);
				acq_cnt <= acq_cnt + 8'd1;
			end
			mst[M_GAP]: if (tmr == 0) begin blk <= 0; pc <= 0; opp <= 1'b0; mst <= oh(M_BLK); end
			       else if (tk) tmr <= tmr - 10'd1;
			// ---- one block: [bus clear] [segment] offset, read 128 bytes into raw
			mst[M_BLK]: if (!opp) begin
				m_go <= 1'b1; opp <= 1'b1;
				m_cmd <= pc_cmd; m_wd <= pc_wd; m_ack <= (pc == 10) && (bc != 7'd127);
			end else if (m_done) begin
				opp <= 1'b0;
				if (m_tmo) begin err <= E_TMO; mst <= oh(M_FAIL); end
				else case (pc)
				4'd0: pc <= 4'd1;
				4'd1: pc <= 4'd5;
				4'd2, 4'd5, 4'd8: pc <= pc + 4'd1;
				4'd3, 4'd4, 4'd6, 4'd7, 4'd9:
					if (m_nack) begin err <= E_NAK; pc <= 4'd12; end
					else begin
						pc <= pc + 4'd1;
						bc <= 0; sum <= 0; hdr_ok <= 1'b1;
					end
				4'd10: begin
					ra <= {blk != 0, bc}; rwd <= m_rdata; rwe <= 1'b1;
					sum <= sum + m_rdata;
					if (blk == 0) begin
						if (bc < 8 && m_rdata != hdr_byte) hdr_ok <= 1'b0;
						if (bc == 18 && m_rdata != 8'd1) hdr_ok <= 1'b0;
						if (bc == 19) vminor <= m_rdata;
						if (bc == 20) vin <= m_rdata;
						if (bc == 126) nexts <= m_rdata;
					end else begin
						if (bc == 0) xtag <= m_rdata;
						if (bc == 1) rev <= m_rdata;
						if (bc == 2) d_in <= m_rdata;
						if (bc == 3) f3 <= m_rdata;
					end
					bc <= bc + 7'd1;
					if (bc == 7'd127) pc <= 4'd11;
				end
				4'd11: mst <= oh(M_CHK);
				default: mst <= oh(M_FAIL);      // STOP after a NAK
				endcase
			end
			mst[M_CHK]: begin
				cnd <= 0; ca <= 8'd54; j <= 0; ph <= 0; best_valid <= 1'b0; sup_c <= 0; ncea <= 0;
				if (blk == 0) begin
					if (sum != 0) begin err <= E_CSUM; mst <= oh(M_FAIL); end
					else if (!hdr_ok) begin err <= E_HDR; mst <= oh(M_FAIL); end
					else if (nexts == 0) begin has_cea <= 1'b0; mst <= oh(M_P0); end
					else begin blk <= 2'd1; pc <= 4'd5; mst <= oh(M_BLK); end
				end else begin
					if (sum != 0) begin err <= E_XSUM; mst <= oh(M_FAIL); end
					else if (xtag == 8'h02) begin
						has_cea <= 1'b1;
						mst <= (d_in != 0 && (d_in < 8'd4 || d_in > 8'd127)) ? oh(M_UNP) : oh(M_P0);
					end else if (blk == 2'd3 || {6'd0, blk} == nexts) begin has_cea <= 1'b0; mst <= oh(M_P0); end
					else begin blk <= blk + 2'd1; pc <= 4'd2; mst <= oh(M_BLK); end
				end
			end
			mst[M_FAIL]: if (att == ATT_W) begin res_ok <= 1'b0; mst <= oh(M_DEC); end
			        else begin att <= att + 2'd1; tmr <= GAP_W; mst <= oh(M_GAP); end
			mst[M_UNP]: begin err <= E_UNP; res_ok <= 1'b0; mst <= oh(M_DEC); end
			// ---- pass 0: descriptor bytes 0,1,2,3,4,5,7,10,17 of each candidate
			mst[M_P0]: if (ph == 0) begin ra <= ca + off_j; rwait <= 1'b1; ph <= 2'd1; end
			else begin
				case (j)
				5'd0: dr0 <= rd;  5'd1: dr1 <= rd;  5'd2: dr2 <= rd; 5'd3: dr3 <= rd; 5'd4: dr4 <= rd;
				5'd5: dr5 <= rd;  5'd6: dr7 <= rd;  5'd7: dr10 <= rd; default: dr17 <= rd;
				endcase
				ph <= 0;
				if (j == 5'd8) mst <= oh(M_P0E); else j <= j + 5'd1;
			end
			mst[M_P0E]: begin
				j <= 0;
				if (e_better) begin best_valid <= 1'b1; best_key <= e_key; best_addr <= ca; end
				if (cnd < 4) begin
					isdtd_b[cnd[1:0]] <= e_isdtd;
					sup_b[cnd[1:0]]   <= e_sup;
					rng_b[cnd[1:0]]   <= !e_isdtd && dr3 == 8'hfd;
					cvt_b[cnd[1:0]]   <= dr10 == 8'd2 || dr10 == 8'd4;
					if (cnd != 3) begin cnd <= cnd + 4'd1; ca <= ca + 8'd18; mst <= oh(M_P0); end
					else if (has_cea && dd <= 8'd109) begin cnd <= 4'd4; ca <= 8'd128 + dd; mst <= oh(M_P0); end
					else mst <= oh(M_CH);
				end else if (!e_isdtd) mst <= oh(M_CH);
				else begin
					sup_c[cnd - 4'd4] <= e_sup;
					ncea <= cnd[2:0] - 3'd3;
					if (ca >= 8'd220) mst <= oh(M_CH);       // ca + 36 > 255
					else begin cnd <= cnd + 4'd1; ca <= ca + 8'd18; mst <= oh(M_P0); end
				end
				// set up the CEA pass (M_CH goes straight to the base pass without a CEA block)
				r <= 8'd132; w <= 8'd132; endr <= has_cea ? 8'd128 + ((rev >= 8'd3) ? dd : 8'd4) : 8'd132;
				rates <= 0; depths <= 0; lpcm <= 1'b0; has_vcdb <= 1'b0; svd16 <= 1'b0; svd4 <= 1'b0;
				o <= 0; s <= 0; kk <= 0; std1080 <= 1'b0; std720 <= 1'b0;
			end
			// ---- CEA pass: data block headers
			mst[M_CH]: if (!has_cea) begin ph <= 0; mst <= oh(M_B); end
			else if (r == endr) begin j <= 0; mst <= oh(M_CAUD); end
			else if (ph == 0) begin ra <= r; rwait <= 1'b1; ph <= 2'd1; end
			else if (ph == 1) ph <= 2'd2;      // hq / beq / be_over load
			else begin
				ph <= 0;
				tag <= hq[7:5]; len <= hq[4:0]; bel <= beq; pi <= 5'd1; sadpos <= 0; lim <= 5'd31; j <= 0;
				if (be_over) mst <= oh(M_UNP);
				else if (hq[4:0] == 0) r <= beq;
				else case (hq[7:5])
				3'd1: begin kind <= K_AUD; mst <= oh(M_CPL); end
				3'd2: begin kind <= K_SVD; hw <= w; w <= w + 8'd1; mst <= oh(M_CPL); end
				3'd4: begin kind <= K_SPK; hw <= w; w <= w + 8'd1; mst <= oh(M_CPL); end
				3'd3: if (hq[4:0] >= 5) begin kind <= K_VS; ouiok <= 1'b1; mst <= oh(M_CPRE); end
				      else r <= beq;
				3'd7: if (hq[4:0] >= 2) begin kind <= K_VC; mst <= oh(M_CPRE); end
				      else r <= beq;
				default: r <= beq;
				endcase
			end
			// OUI (HDMI VSDB) / extended tag (VCDB) before deciding to keep a block
			mst[M_CPRE]: if (ph == 0) begin ra <= r + 8'd1 + {3'd0, j}; rwait <= 1'b1; ph <= 2'd1; end
			else begin
				ph <= 0;
				if (kind == K_VC || j == 2) begin
					if ((kind == K_VC) ? (rd == 8'h00) : (ouiok && rd == 8'h00)) begin
						hw <= w; w <= w + 8'd1; mst <= oh(M_CPL);
					end else begin r <= bel; mst <= oh(M_CH); end
				end else begin
					if (rd != ((j == 0) ? 8'h03 : 8'h0c)) ouiok <= 1'b0;
					j <= j + 5'd1;
				end
			end
			// payload bytes
			mst[M_CPL]: if (ph == 0) begin ra <= r + {3'd0, pi}; rwait <= 1'b1; ph <= 2'd1; end
			else begin
				ph <= 0;
				if (kind == K_AUD) begin
					if (sadpos == 0) begin cur <= (rd[6:3] == 4'd1); if (rd[6:3] == 4'd1) lpcm <= 1'b1; end
					else if (sadpos == 1) begin if (cur) rates <= rates | rd[2:0]; end
					else if (cur) depths <= depths | rd[2:0];
					sadpos <= (sadpos == 2) ? 2'd0 : sadpos + 2'd1;
				end
				if (kind == K_SVD && vic_ok && (vic == 8'd16 || vic == 8'd76)) svd16 <= 1'b1;
				if (kind == K_SVD && vic_ok && (vic == 8'd4 || vic == 8'd69)) svd4 <= 1'b1;
				if (kind == K_VC) has_vcdb <= 1'b1;
				if (kind == K_VS && pi == 8) lim <= 5'd8 + (rd[7] ? 5'd2 : 5'd0) + ((rd[7] && rd[6]) ? 5'd2 : 5'd0);
				if (p_keep) begin owe <= 1'b1; oa <= w; owd <= p_val; w <= w + 8'd1; end
				if (pi == len) mst <= oh(M_CEND); else pi <= pi + 5'd1;
			end
			mst[M_CEND]: begin
				if (kind != K_AUD) begin
					if (w == hw + 8'd1) w <= hw;
					else begin owe <= 1'b1; oa <= hw; owd <= {tag, w[4:0] - hw[4:0] - 5'd1}; end
				end
				r <= bel; mst <= oh(M_CH);
			end
			// merged LPCM SAD, then the VCDB if missing ("fits" tests are constant compares on w,
			// not 9-bit adds: timing, the add + compare carry chains led the sysclk critical path)
			mst[M_CAUD]: if (j == 0 && !((lpcm || basic) && a_rates != 0 && w <= 8'd251)) mst <= oh(M_CVC);  // w + 4 <= 255
			else begin
				owe <= 1'b1; oa <= w; w <= w + 8'd1;
				owd <= (j == 0) ? 8'h23 : (j == 1) ? 8'h09 : (j == 2) ? {5'd0, a_rates} : {5'd0, a_dep};
				if (j == 3) begin j <= 0; mst <= oh(M_CVC); end else j <= j + 5'd1;
			end
			mst[M_CVC]: if (j == 0 && !(!has_vcdb && w <= 8'd252)) begin   // w + 3 <= 255
				dstart <= w; kept <= 0; k <= 0; ca <= 8'd128 + dd; ph <= 0; mst <= oh(M_CDTD);
			end else begin
				owe <= 1'b1; oa <= w; w <= w + 8'd1;
				owd <= (j == 0) ? 8'he2 : (j == 1) ? 8'h00 : 8'h40;
				if (j == 2) begin j <= 0; dstart <= w + 8'd1; kept <= 0; k <= 0; ca <= 8'd128 + dd; ph <= 0; mst <= oh(M_CDTD); end
				else j <= j + 5'd1;
			end
			// supported CEA DTDs, while they fit
			mst[M_CDTD]: if (j == 0 && ph == 0 && k == ncea) mst <= oh(M_CFILL);
			else if (j == 0 && ph == 0 && !(sup_c[k] && w <= 8'd237)) begin   // w + 18 <= 255
				k <= k + 3'd1; ca <= ca + 8'd18;
			end else if (ph == 0) begin ra <= ca + {3'd0, j}; rwait <= 1'b1; ph <= 2'd1; end
			else begin
				ph <= 0;
				owe <= 1'b1; oa <= w; owd <= rd; w <= w + 8'd1;
				if (j == 17) begin j <= 0; k <= k + 3'd1; ca <= ca + 8'd18; kept <= kept + 3'd1; end
				else j <= j + 5'd1;
			end
			mst[M_CFILL]: if (w == 8'd255) begin j <= 0; mst <= oh(M_CFIN); end
			         else begin owe <= 1'b1; oa <= w; owd <= 8'd0; w <= w + 8'd1; end
			mst[M_CFIN]: begin
				owe <= 1'b1; oa <= 8'd128 + {3'd0, j};
				owd <= (j == 0) ? 8'h02 : (j == 1) ? 8'h03 : (j == 2) ? dstart - 8'd128 : {f3[7:6], 3'd0, nat};
				if (j == 3) begin ph <= 0; mst <= oh(M_B); end else j <= j + 5'd1;
			end
			// ---- base block
			mst[M_B]: if (o == 7'd126) begin
				owe <= 1'b1; oa <= 8'd126; owd <= {7'd0, has_cea}; mst <= oh(M_CM0);
			end else if (o < 7'd38) begin
				if (ph == 0) begin ra <= {1'b0, o}; rwait <= 1'b1; ph <= 2'd1; end
				else begin
					ph <= 0; o <= o + 7'd1;
					owe <= 1'b1; oa <= {1'b0, o};
					owd <= (o == 7'd20 && v14d) ? ((rd & 8'h8f) | 8'h20) : (o == 7'd24 && v14d) ? (rd & 8'he7) : rd;
				end
			end else if (o < 7'd54) begin
				if (!o[0]) begin                    // pair: read b1 first, then b0
					if (ph == 0) begin ra <= {1'b0, o} + 8'd1; rwait <= 1'b1; ph <= 2'd1; end
					else if (ph == 1) begin b1s <= rd; ra <= {1'b0, o}; rwait <= 1'b1; ph <= 2'd2; end
					else begin
						ph <= 0; o <= o + 7'd1;
						stdkeep <= std_ok;
						if (rd == 8'd209 && b1s == 8'hc0) std1080 <= 1'b1;
						if (rd == 8'd129 && b1s == 8'hc0) std720 <= 1'b1;
						owe <= 1'b1; oa <= {1'b0, o}; owd <= std_ok ? rd : 8'h01;
					end
				end else if (ph == 0) begin ra <= {1'b0, o}; rwait <= 1'b1; ph <= 2'd1; end
				else begin
					ph <= 0; o <= o + 7'd1;
					owe <= 1'b1; oa <= {1'b0, o}; owd <= stdkeep ? rd : 8'h01;
				end
			end else begin                          // descriptor slots
				if (ph == 0) begin ra <= (smode == SM_MOVE) ? best_addr + {3'd0, kk} : {1'b0, o}; rwait <= 1'b1; ph <= 2'd1; end
				else begin
					ph <= 0; o <= o + 7'd1;
					owe <= 1'b1; oa <= {1'b0, o}; owd <= slot_val;
					if (kk == 17) begin kk <= 0; s <= s + 2'd1; end else kk <= kk + 5'd1;
				end
			end
			// ---- commit into the inactive bank, checksums, Fletcher-32
			mst[M_CM0]: begin oa <= 0; ci <= 0; csum <= 0; h1 <= 0; h2 <= 0; mst <= oh(M_CM1); end
			mst[M_CM1]: begin oa <= 8'd1; mst <= oh(M_CM); end            // od = outm[0] from the next clock
			mst[M_CM]: begin
				swe <= 1'b1; swa <= {~bank, ci[7:0]}; swd <= cm_v;
				csum <= (ci[6:0] == 7'd127) ? 8'd0 : csum + cm_v;
				cm_q <= cm_v; hv <= 1'b1;
				oa <= ci[7:0] + 8'd2; ci <= ci + 9'd1;               // registered read: one ahead
				if (ci == 9'd255) mst <= oh(M_CMH);
			end
			// the hash pipeline drains (2 clocks), then the pair is final
			mst[M_CMH]: if (!hv && !hv2) begin
				newhash <= {h2, h1}; res_ok <= 1'b1; mst <= oh(M_DEC);
			end
			mst[M_DEC]: begin
				moved_f <= res_ok && moved;
				builtin_f <= res_ok && isdtd_b[0] && !sup_b[0] && !best_valid;
				if (res_ok) begin
					err <= E_OK;
					if (ext_en && newhash == cur_hash) mst <= oh(M_IDLE);
					else begin pend_ext <= 1'b1; mst <= oh(M_PEND); end
				end else if (!ext_en) mst <= oh(M_IDLE);
				else begin pend_ext <= 1'b0; mst <= oh(M_PEND); end
			end
			// ---- switch the served EDID while the source HPD is low and the DDC slave idle
			mst[M_PEND]: if (!src_hpd && (!i2c_busy || bz == BSY_W)) begin
				ext_en <= pend_ext;
				if (pend_ext) begin bank <= ~bank; cur_hash <= newhash; end
				changed <= 1'b1; chg_cnt <= chg_cnt + 8'd1; mst <= oh(M_IDLE);
			end else if (src_hpd && rp_t == 0) begin
				replug <= 1'b1; rp_t <= RPL_W;
			end
			default: mst <= oh(M_IDLE);
			endcase
			if (db_evt || rescan) trig <= 1'b1;
		end
	end

	assign hold = !mst[M_IDLE] || trig;
	wire [2:0] nx = (nexts > 8'd7) ? 3'd7 : nexts[2:0];
	assign status = {chg_cnt, acq_cnt, att, nx, has_cea, builtin_f, moved_f, hpd_db, hold, bank, ext_en, err};
endmodule
