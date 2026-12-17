// Mode A top (Phase 7): the functional integration that mode_a_draft_top.v stands in for.
//   hdmi_rx_board  passthrough repeater, audio, EDID proxy (rtl/hdmi), DEBUG = 0,
//                  STATUS_GP0 = 1, MSYS_CORE = 1 (clk_core from msys: 71.43 MHz with TX_BUFIO), CAPTURE = 2
//                  (capture engine and PS7 outside); drop-out fixes on (FIX_MODES, fixed at
//                  build time), DIAG = 0 by default: no hdmi_diag counters (user 2026-12-15: +747 FF too
//                  many for mode A); DIAG = 1 for diagnostic images only (cp33, user 2026-12-16);
//                  TX_CLEAN = 1: the TX clocks from a clean-up stage in bank 35 (docs/phases/data/tx-B.md);
//                  TX_BUFIO = 1: that stage is bank 35's MMCM, the serialisers on BUFIO + BUFR / 5, msys
//                  on bank 35's PLL (docs/phases/data/tx-D.md)
//   ps7_mode_a     PS7 (GP0, HP0-3, IRQF2P[1:0]), GP0 split, audio capture engine (rtl/ps7)
//   fe_video       video half of the front end (rtl/fe): tap -> YCbCr 4:2:0, MB-tiled input
//                  frames in DDR through S_AXI_HP1
//   enc_top        encoder half (rtl/enc): h264_core, feeder, reference store and NAL ring
//                  masters on S_AXI_HP2 / HP3 (core clock), registers at 0x43C10000
// The passthrough does not depend on any of the capture logic: the video half only
// listens on the tap, and the PS side only on the audio FIFO's read port.
// Boundary between the halves: docs/frontend-interface.md. Registers:
// docs/encoder-interface.md, docs/capture-interface.md. Pins: constraints/pynq_z1_hdmi.xdc
// (no pin of its own; rtl/top/pynq_z1_mode_a.xdc).
//
// Not timing-closed and not on the board yet (docs/phases/data/enc/encoder-half.md).
`default_nettype none
module mode_a_top #(
	parameter integer DIAG = 0,  // hdmi_diag on BSCANE2 USER3: 1 full, 2 lite (diagnostic images only: cp33 full, cp34 lite)
	parameter MMCM_BW = "OPTIMIZED",  // RX MMCM BANDWIDTH (hdmi_rx_board)
	// HDMI OUT clocking (docs/phases/data/tx-D.md): 1 = bank 35's MMCM (TX_MMCM_BW) + BUFIO / BUFR, msys on
	// bank 35's PLL (clk_core 71.43 MHz); 0 = tx-B's clean-up PLL + BUFGs (clk_core 71.67 MHz)
	parameter integer TX_BUFIO = 1,
	parameter TX_MMCM_BW = "LOW"
) (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb
);
	wire         cclk, clocked, vclk, vrst, aclk, aresetn;
	wire [27:0]  vtap;
	wire [52:0]  vmode;
	wire [20:0]  vavi;
	wire         cap_valid, cap_ready, gp0_st_clr;
	wire [63:0]  cap_data;
	wire [32:0]  pts_gray, pts_now;
	wire [127:0] gp0_st;
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(2), .DEBUG(0), .MSYS_CORE(1),
		.STATUS_GP0(1), .DIAG(DIAG), .TX_CLEAN(1), .MMCM_BW(MMCM_BW),
		.TX_BUFIO(TX_BUFIO), .TX_MMCM_BW(TX_MMCM_BW)) b (
		.sysclk(sysclk), .hdmi_in_clk_p(hdmi_in_clk_p), .hdmi_in_clk_n(hdmi_in_clk_n),
		.hdmi_in_data_p(hdmi_in_data_p), .hdmi_in_data_n(hdmi_in_data_n), .hdmi_in_hpd(hdmi_in_hpd),
		.hdmi_in_scl(hdmi_in_scl), .hdmi_in_sda(hdmi_in_sda), .hdmi_out_hpd(hdmi_out_hpd),
		.hdmi_out_scl(hdmi_out_scl), .hdmi_out_sda(hdmi_out_sda), .hdmi_out_clk_p(hdmi_out_clk_p),
		.hdmi_out_clk_n(hdmi_out_clk_n), .hdmi_out_data_p(hdmi_out_data_p), .hdmi_out_data_n(hdmi_out_data_n),
		.btn(btn), .led(led), .rgb(rgb), .clk_core(cclk), .clk_core_locked(clocked), .ps_clk(),
		.vid_clk(vclk), .vid_rst(vrst), .vid_tap(vtap), .vid_mode(vmode),
		.cap_clk(aclk), .cap_valid(cap_valid), .cap_data(cap_data), .cap_ready(cap_ready),
		.pts_gray(pts_gray), .gp0_st(gp0_st), .gp0_st_clr(gp0_st_clr), .vid_avi(vavi));

	// core-clock reset: from the MMCM's lock (configuration; the soft reset is CTRL[8])
	wire crst;
	reset_sync rcore (.clk(cclk), .arst(~clocked), .rst(crst));

	// ---------------- PS7
	wire [11:0] e_awid, e_arid, e_bid, e_rid;
	wire [31:0] e_awaddr, e_araddr, e_wdata, e_rdata;
	wire [3:0]  e_awlen, e_arlen, e_wstrb;
	wire [1:0]  e_bresp, e_rresp;
	wire        e_awvalid, e_awready, e_wvalid, e_wready, e_wlast, e_bvalid, e_bready;
	wire        e_arvalid, e_arready, e_rvalid, e_rready, e_rlast, e_irq;
	wire [3:0]  axi_cache;
	wire [2:0]  axi_prot;
	wire [31:0] h1_awaddr, h2_araddr, h2_awaddr, h3_araddr, h3_awaddr;
	wire [3:0]  h1_awlen, h2_arlen, h2_awlen, h3_arlen, h3_awlen;
	wire [63:0] h1_wdata, h2_rdata, h2_wdata, h3_rdata, h3_wdata;
	wire [7:0]  h1_wstrb, h3_wstrb;
	wire [1:0]  h1_bresp, h2_rresp, h2_bresp, h3_rresp, h3_bresp;
	wire        h1_awvalid, h1_awready, h1_wlast, h1_wvalid, h1_wready, h1_bvalid, h1_bready;
	wire        h2_arvalid, h2_arready, h2_rlast, h2_rvalid, h2_rready;
	wire        h2_awvalid, h2_awready, h2_wlast, h2_wvalid, h2_wready, h2_bvalid, h2_bready;
	wire        h3_arvalid, h3_arready, h3_rlast, h3_rvalid, h3_rready;
	wire        h3_awvalid, h3_awready, h3_wlast, h3_wvalid, h3_wready, h3_bvalid, h3_bready;
	ps7_mode_a ps (.aclk(aclk), .aresetn(aresetn), .clk_core(cclk),
		.cap_valid(cap_valid), .cap_data(cap_data), .cap_ready(cap_ready), .pts_gray(pts_gray),
		.gp0_st(gp0_st), .gp0_st_clr(gp0_st_clr), .pts_now(pts_now),
		.enc_awid(e_awid), .enc_awaddr(e_awaddr), .enc_awlen(e_awlen), .enc_awvalid(e_awvalid),
		.enc_awready(e_awready), .enc_wdata(e_wdata), .enc_wstrb(e_wstrb), .enc_wlast(e_wlast),
		.enc_wvalid(e_wvalid), .enc_wready(e_wready), .enc_bid(e_bid), .enc_bresp(e_bresp),
		.enc_bvalid(e_bvalid), .enc_bready(e_bready), .enc_arid(e_arid), .enc_araddr(e_araddr),
		.enc_arlen(e_arlen), .enc_arvalid(e_arvalid), .enc_arready(e_arready), .enc_rid(e_rid),
		.enc_rdata(e_rdata), .enc_rresp(e_rresp), .enc_rlast(e_rlast), .enc_rvalid(e_rvalid),
		.enc_rready(e_rready), .enc_irq(e_irq), .axi_cache(axi_cache), .axi_prot(axi_prot),
		.hp1_awaddr(h1_awaddr), .hp1_awlen(h1_awlen), .hp1_awvalid(h1_awvalid), .hp1_awready(h1_awready),
		.hp1_wdata(h1_wdata), .hp1_wstrb(h1_wstrb), .hp1_wlast(h1_wlast), .hp1_wvalid(h1_wvalid),
		.hp1_wready(h1_wready), .hp1_bresp(h1_bresp), .hp1_bvalid(h1_bvalid), .hp1_bready(h1_bready),
		.hp2_araddr(h2_araddr), .hp2_arlen(h2_arlen), .hp2_arvalid(h2_arvalid), .hp2_arready(h2_arready),
		.hp2_rdata(h2_rdata), .hp2_rresp(h2_rresp), .hp2_rlast(h2_rlast), .hp2_rvalid(h2_rvalid),
		.hp2_rready(h2_rready),
		.hp2_awaddr(h2_awaddr), .hp2_awlen(h2_awlen), .hp2_awvalid(h2_awvalid), .hp2_awready(h2_awready),
		.hp2_wdata(h2_wdata), .hp2_wlast(h2_wlast), .hp2_wvalid(h2_wvalid), .hp2_wready(h2_wready),
		.hp2_bresp(h2_bresp), .hp2_bvalid(h2_bvalid), .hp2_bready(h2_bready),
		.hp3_araddr(h3_araddr), .hp3_arlen(h3_arlen), .hp3_arvalid(h3_arvalid), .hp3_arready(h3_arready),
		.hp3_rdata(h3_rdata), .hp3_rresp(h3_rresp), .hp3_rlast(h3_rlast), .hp3_rvalid(h3_rvalid),
		.hp3_rready(h3_rready),
		.hp3_awaddr(h3_awaddr), .hp3_awlen(h3_awlen), .hp3_awvalid(h3_awvalid), .hp3_awready(h3_awready),
		.hp3_wdata(h3_wdata), .hp3_wstrb(h3_wstrb), .hp3_wlast(h3_wlast), .hp3_wvalid(h3_wvalid),
		.hp3_wready(h3_wready), .hp3_bresp(h3_bresp), .hp3_bvalid(h3_bvalid), .hp3_bready(h3_bready));

	// ---------------- the two halves of the front end
	wire        fe_enable, rel_valid, frm_valid, frm_ready, drop_pulse;
	wire [31:0] fe_cfg, in_base;
	wire [1:0]  rel_buf, frm_buf;
	wire [32:0] frm_pts;
	wire [7:0]  frm_mbw, frm_mbh, frm_flags;
	wire [3:0]  fe_err;
	fe_video fe (.vid_clk(vclk), .vid_rst(vrst), .vid_tap(vtap), .vid_mode(vmode), .vid_avi(vavi),
		.pts_gray(pts_gray), .ps_clk(aclk), .fe_enable(fe_enable), .fe_cfg(fe_cfg), .in_base(in_base),
		.axi_cache(axi_cache), .axi_prot(axi_prot), .rel_valid(rel_valid), .rel_buf(rel_buf),
		.frm_valid(frm_valid), .frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts),
		.frm_mbw(frm_mbw), .frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse),
		.fe_err(fe_err),
		.hp_awaddr(h1_awaddr), .hp_awlen(h1_awlen), .hp_awcache(), .hp_awprot(), .hp_awvalid(h1_awvalid),
		.hp_awready(h1_awready), .hp_wdata(h1_wdata), .hp_wstrb(h1_wstrb), .hp_wlast(h1_wlast),
		.hp_wvalid(h1_wvalid), .hp_wready(h1_wready), .hp_bresp(h1_bresp), .hp_bvalid(h1_bvalid),
		.hp_bready(h1_bready));

	enc_top enc (.aclk(aclk), .aresetn(aresetn),
		.awid(e_awid), .awaddr(e_awaddr), .awlen(e_awlen), .awvalid(e_awvalid), .awready(e_awready),
		.wdata(e_wdata), .wstrb(e_wstrb), .wlast(e_wlast), .wvalid(e_wvalid), .wready(e_wready),
		.bid(e_bid), .bresp(e_bresp), .bvalid(e_bvalid), .bready(e_bready),
		.arid(e_arid), .araddr(e_araddr), .arlen(e_arlen), .arvalid(e_arvalid), .arready(e_arready),
		.rid(e_rid), .rdata(e_rdata), .rresp(e_rresp), .rlast(e_rlast), .rvalid(e_rvalid), .rready(e_rready),
		.irq(e_irq), .pts_now(pts_now), .src_w(vmode[25:13]), .src_h(vmode[49:38]),
		.fe_enable(fe_enable), .fe_cfg(fe_cfg), .in_base(in_base), .axi_cache(axi_cache),
		.axi_prot(axi_prot), .rel_valid(rel_valid), .rel_buf(rel_buf), .frm_valid(frm_valid),
		.frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts), .frm_mbw(frm_mbw),
		.frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse), .fe_err(fe_err),
		.clk(cclk), .rst(crst),
		.ref_araddr(h2_araddr), .ref_arlen(h2_arlen), .ref_arvalid(h2_arvalid), .ref_arready(h2_arready),
		.ref_rdata(h2_rdata), .ref_rresp(h2_rresp), .ref_rlast(h2_rlast), .ref_rvalid(h2_rvalid),
		.ref_rready(h2_rready),
		.nal_awaddr(h2_awaddr), .nal_awlen(h2_awlen), .nal_awvalid(h2_awvalid), .nal_awready(h2_awready),
		.nal_wdata(h2_wdata), .nal_wlast(h2_wlast), .nal_wvalid(h2_wvalid), .nal_wready(h2_wready),
		.nal_bresp(h2_bresp), .nal_bvalid(h2_bvalid), .nal_bready(h2_bready),
		.in_araddr(h3_araddr), .in_arlen(h3_arlen), .in_arvalid(h3_arvalid), .in_arready(h3_arready),
		.in_rdata(h3_rdata), .in_rresp(h3_rresp), .in_rlast(h3_rlast), .in_rvalid(h3_rvalid),
		.in_rready(h3_rready),
		.rec_awaddr(h3_awaddr), .rec_awlen(h3_awlen), .rec_awvalid(h3_awvalid), .rec_awready(h3_awready),
		.rec_wdata(h3_wdata), .rec_wstrb(h3_wstrb), .rec_wlast(h3_wlast), .rec_wvalid(h3_wvalid),
		.rec_wready(h3_wready), .rec_bresp(h3_bresp), .rec_bvalid(h3_bvalid), .rec_bready(h3_bready),
		.sim_n_err());
endmodule
`default_nettype wire
