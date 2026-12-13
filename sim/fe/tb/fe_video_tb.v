// Bench top for fe_video: the real mode detector and PTS counter in front of it, as in
// hdmi_rx_board. The PTS counter ticks fast (PTS_INC / PTS_MOD of sys_clk) and
// HALVE_BELOW is scaled to match, so small frames exercise the frame-rate rule.
`default_nettype none
module fe_video_tb #(
	parameter integer HALVE_BELOW = 600,
	parameter integer PTS_INC     = 2,
	parameter integer PTS_MOD     = 25,
	parameter integer FIFO_AW     = 9,
	parameter integer BUG         = 0
) (
	input  wire        vid_clk,
	input  wire        vid_rst,
	input  wire [27:0] vid_tap,
	input  wire [20:0] vid_avi,
	input  wire        sys_clk,
	input  wire        ps_clk,
	input  wire        fe_enable,
	input  wire [31:0] fe_cfg,
	input  wire [31:0] in_base,
	input  wire        rel_valid,
	input  wire [1:0]  rel_buf,
	output wire        frm_valid,
	input  wire        frm_ready,
	output wire [1:0]  frm_buf,
	output wire [32:0] frm_pts,
	output wire [7:0]  frm_mbw,
	output wire [7:0]  frm_mbh,
	output wire [7:0]  frm_flags,
	output wire        drop_pulse,
	output wire [3:0]  fe_err,
	output wire [31:0] hp_awaddr,
	output wire [3:0]  hp_awlen,
	output wire [3:0]  hp_awcache,
	output wire [2:0]  hp_awprot,
	output wire        hp_awvalid,
	input  wire        hp_awready,
	output wire [63:0] hp_wdata,
	output wire [7:0]  hp_wstrb,
	output wire        hp_wlast,
	output wire        hp_wvalid,
	input  wire        hp_wready,
	input  wire [1:0]  hp_bresp,
	input  wire        hp_bvalid,
	output wire        hp_bready,
	output wire [32:0] pts,
	output wire [52:0] vid_mode
);
	wire [12:0] h_total, h_active;
	wire [11:0] v_total, v_active;
	wire        h_pol, v_pol, interlaced;
	rx_mode_detect md (.clk(vid_clk), .de(vid_tap[27]), .hsync(vid_tap[26]), .vsync(vid_tap[25]),
		.h_total(h_total), .h_active(h_active), .v_total(v_total), .v_active(v_active),
		.h_pol(h_pol), .v_pol(v_pol), .interlaced(interlaced), .frames());
	assign vid_mode = {interlaced, h_pol, v_pol, v_active, v_total, h_active, h_total};
	wire [32:0] pts_gray;
	pts90k #(.INC(PTS_INC), .MOD(PTS_MOD)) ptsc (.clk(sys_clk), .pts(pts), .pts_gray(pts_gray), .tick());
	fe_video #(.HALVE_BELOW(HALVE_BELOW), .FIFO_AW(FIFO_AW), .BUG(BUG)) dut (
		.vid_clk(vid_clk), .vid_rst(vid_rst), .vid_tap(vid_tap), .vid_mode(vid_mode), .vid_avi(vid_avi),
		.pts_gray(pts_gray), .ps_clk(ps_clk), .fe_enable(fe_enable), .fe_cfg(fe_cfg), .in_base(in_base),
		.axi_cache(4'b0011), .axi_prot(3'b000), .rel_valid(rel_valid), .rel_buf(rel_buf),
		.frm_valid(frm_valid), .frm_ready(frm_ready), .frm_buf(frm_buf), .frm_pts(frm_pts),
		.frm_mbw(frm_mbw), .frm_mbh(frm_mbh), .frm_flags(frm_flags), .drop_pulse(drop_pulse),
		.fe_err(fe_err), .hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache),
		.hp_awprot(hp_awprot), .hp_awvalid(hp_awvalid), .hp_awready(hp_awready), .hp_wdata(hp_wdata),
		.hp_wstrb(hp_wstrb), .hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready),
		.hp_bresp(hp_bresp), .hp_bvalid(hp_bvalid), .hp_bready(hp_bready));
endmodule
`default_nettype wire
