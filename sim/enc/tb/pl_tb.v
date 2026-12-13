// Whole-PL bench top for mode A: fe_video (rtl/fe) + enc_top (rtl/enc, real h264_core) wired
// as in rtl/top/mode_a_top.v, without hdmi_rx_board and the PS7: the video tap, the AVI
// fields and the clocks are driven by the bench, the mode detector and the PTS counter are
// the real ones (as in sim/fe/tb/fe_video_tb.v, PTS scaled the same way), M_AXI_GP0 and the
// five AXI channel sets (S_AXI_HP1 write: hp_*; HP2: ref_* / nal_*; HP3: in_* / rec_*) are
// ports for the cocotb models.
`default_nettype none
module pl_tb #(
	parameter integer HALVE_BELOW = 600,
	parameter integer PTS_INC     = 2,
	parameter integer PTS_MOD     = 25
) (
	input  wire        vid_clk,
	input  wire        vid_rst,
	input  wire [27:0] vid_tap,
	input  wire [20:0] vid_avi,
	input  wire        sys_clk,
	output wire [32:0] pts,
	// FCLK0
	input  wire        aclk,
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
	output wire        irq,
	output wire [3:0]  axi_cache,
	output wire [2:0]  axi_prot,
	// boundary between the halves (observed by the bench)
	output wire        fe_enable, rel_valid, frm_valid, frm_ready, drop_pulse,
	output wire [1:0]  rel_buf, frm_buf,
	output wire [32:0] frm_pts,
	output wire [7:0]  frm_mbw, frm_mbh, frm_flags,
	output wire [3:0]  fe_err,
	// S_AXI_HP1 write (aclk): input frames
	output wire [31:0] hp_awaddr, output wire [3:0] hp_awlen, output wire hp_awvalid,
	input  wire        hp_awready,
	output wire [63:0] hp_wdata,  output wire [7:0] hp_wstrb, output wire hp_wlast,
	output wire        hp_wvalid, input  wire       hp_wready,
	input  wire [1:0]  hp_bresp,  input  wire       hp_bvalid, output wire hp_bready,
	// core clock
	input  wire        clk,
	input  wire        rst,
	output wire [31:0] ref_araddr, output wire [3:0] ref_arlen, output wire ref_arvalid,
	input  wire        ref_arready,
	input  wire [63:0] ref_rdata,  input  wire [1:0] ref_rresp, input  wire ref_rlast,
	input  wire        ref_rvalid, output wire       ref_rready,
	output wire [31:0] nal_awaddr, output wire [3:0] nal_awlen, output wire nal_awvalid,
	input  wire        nal_awready,
	output wire [63:0] nal_wdata,  output wire       nal_wlast, output wire nal_wvalid,
	input  wire        nal_wready,
	input  wire [1:0]  nal_bresp,  input  wire       nal_bvalid, output wire nal_bready,
	output wire [31:0] in_araddr,  output wire [3:0] in_arlen,  output wire in_arvalid,
	input  wire        in_arready,
	input  wire [63:0] in_rdata,   input  wire [1:0] in_rresp,  input  wire in_rlast,
	input  wire        in_rvalid,  output wire       in_rready,
	output wire [31:0] rec_awaddr, output wire [3:0] rec_awlen, output wire rec_awvalid,
	input  wire        rec_awready,
	output wire [63:0] rec_wdata,  output wire [7:0] rec_wstrb, output wire rec_wlast,
	output wire        rec_wvalid, input  wire       rec_wready,
	input  wire [1:0]  rec_bresp,  input  wire       rec_bvalid, output wire rec_bready,
	output wire [31:0] sim_n_err
);
	wire [12:0] h_total, h_active;
	wire [11:0] v_total, v_active;
	wire        h_pol, v_pol, interlaced;
	rx_mode_detect md (.clk(vid_clk), .de(vid_tap[27]), .hsync(vid_tap[26]), .vsync(vid_tap[25]),
		.h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active),
		.h_pol(h_pol), .v_pol(v_pol), .interlaced(interlaced), .frames());
	wire [52:0] vid_mode = {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total};
	wire [32:0] pts_gray, pts_now;
	pts90k #(.INC(PTS_INC), .MOD(PTS_MOD)) ptsc (.clk(sys_clk), .pts(pts), .pts_gray(pts_gray), .tick());
	pts_sync ptsy (.clk(aclk), .gray(pts_gray), .pts(pts_now));

	wire [31:0] fe_cfg, in_base;
	fe_video #(.HALVE_BELOW(HALVE_BELOW)) fe (.vid_clk(vid_clk), .vid_rst(vid_rst), .vid_tap(vid_tap),
		.vid_mode(vid_mode), .vid_avi(vid_avi), .pts_gray(pts_gray), .ps_clk(aclk), .fe_enable(fe_enable),
		.fe_cfg(fe_cfg), .in_base(in_base), .axi_cache(axi_cache), .axi_prot(axi_prot),
		.rel_valid(rel_valid), .rel_buf(rel_buf), .frm_valid(frm_valid), .frm_ready(frm_ready),
		.frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw), .frm_mbh(frm_mbh), .frm_flags(frm_flags),
		.drop_pulse(drop_pulse), .fe_err(fe_err),
		.hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(), .hp_awprot(), .hp_awvalid(hp_awvalid),
		.hp_awready(hp_awready), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb), .hp_wlast(hp_wlast),
		.hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid),
		.hp_bready(hp_bready));

	enc_top enc (.aclk(aclk), .aresetn(aresetn),
		.awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
		.wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
		.bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
		.arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
		.rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
		.irq(irq), .pts_now(pts_now), .src_w(vid_mode[25:13]), .src_h(vid_mode[49:38]),
		.fe_enable(fe_enable), .fe_cfg(fe_cfg), .in_base(in_base), .axi_cache(axi_cache),
		.axi_prot(axi_prot), .rel_valid(rel_valid), .rel_buf(rel_buf), .frm_valid(frm_valid),
		.frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw),
		.frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse), .fe_err(fe_err),
		.clk(clk), .rst(rst),
		.ref_araddr(ref_araddr), .ref_arlen(ref_arlen), .ref_arvalid(ref_arvalid), .ref_arready(ref_arready),
		.ref_rdata(ref_rdata), .ref_rresp(ref_rresp), .ref_rlast(ref_rlast), .ref_rvalid(ref_rvalid),
		.ref_rready(ref_rready),
		.nal_awaddr(nal_awaddr), .nal_awlen(nal_awlen), .nal_awvalid(nal_awvalid), .nal_awready(nal_awready),
		.nal_wdata(nal_wdata), .nal_wlast(nal_wlast), .nal_wvalid(nal_wvalid), .nal_wready(nal_wready),
		.nal_bresp(nal_bresp), .nal_bvalid(nal_bvalid), .nal_bready(nal_bready),
		.in_araddr(in_araddr), .in_arlen(in_arlen), .in_arvalid(in_arvalid), .in_arready(in_arready),
		.in_rdata(in_rdata), .in_rresp(in_rresp), .in_rlast(in_rlast), .in_rvalid(in_rvalid),
		.in_rready(in_rready),
		.rec_awaddr(rec_awaddr), .rec_awlen(rec_awlen), .rec_awvalid(rec_awvalid), .rec_awready(rec_awready),
		.rec_wdata(rec_wdata), .rec_wstrb(rec_wstrb), .rec_wlast(rec_wlast), .rec_wvalid(rec_wvalid),
		.rec_wready(rec_wready), .rec_bresp(rec_bresp), .rec_bvalid(rec_bvalid), .rec_bready(rec_bready),
		.sim_n_err(sim_n_err));
endmodule
`default_nettype wire
