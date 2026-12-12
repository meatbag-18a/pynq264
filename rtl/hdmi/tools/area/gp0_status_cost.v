// Cost of the bring-up status words (closure plan A5): the capture engine as in mode A
// (cap_audio STATS = 0) with hdmi_gp0_status on its EXT_ST inputs (ST = 1) or without (ST = 0).
// The difference of the two syntheses is the status path:
//   rtl/top/blk_syn.sh gp0_status_cost st1 "-set ST 1";  rtl/top/blk_syn.sh gp0_status_cost st0 "-set ST 0"
module gp0_status_cost #(parameter integer ST = 1) (
	input  wire        aclk, aresetn,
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
	input  wire        s_valid, input wire [63:0] s_data, output wire s_ready,
	output wire [31:0] hp_awaddr, output wire [3:0] hp_awlen, output wire [3:0] hp_awcache,
	output wire [2:0]  hp_awprot, output wire hp_awvalid, input wire hp_awready,
	output wire [63:0] hp_wdata, output wire [7:0] hp_wstrb, output wire hp_wlast, output wire hp_wvalid,
	input  wire        hp_wready, input wire [1:0] hp_bresp, input wire hp_bvalid, output wire hp_bready,
	output wire        irq, input wire [32:0] pts_now,
	// status sources (they exist in the design with or without the status words)
	input  wire        clk_px, rst_px, clr_px, err_any, err_last,
	input  wire [7:0]  flags, input wire [2:0] lane_locked, input wire v_pol, h_pol,
	input  wire [1:0]  rx_cls, input wire drp_error, core_locked,
	input  wire [12:0] h_active, h_total, input wire [11:0] v_active, v_total, input wire [17:0] rx_khz
);
	wire [127:0] st;
	wire         st_clr;
	generate if (ST) begin : g
		hdmi_gp0_status gs (.clk_px(clk_px), .rst_px(rst_px), .clr_px(clr_px), .clr_tog(st_clr),
			.err_any(err_any), .err_last(err_last), .flags(flags), .lane_locked(lane_locked),
			.v_pol(v_pol), .h_pol(h_pol), .rx_cls(rx_cls), .drp_error(drp_error), .core_locked(core_locked),
			.h_active(h_active), .h_total(h_total), .v_active(v_active), .v_total(v_total),
			.rx_khz(rx_khz), .st(st));
	end else begin : n
		assign st = 128'd0;
	end endgenerate
	cap_audio #(.STATS(0), .EXT_ST(ST)) cap (.aclk(aclk), .aresetn(aresetn),
		.awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
		.wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
		.bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
		.arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
		.rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
		.s_valid(s_valid), .s_data(s_data), .s_ready(s_ready),
		.hp_awaddr(hp_awaddr), .hp_awlen(hp_awlen), .hp_awcache(hp_awcache), .hp_awprot(hp_awprot),
		.hp_awvalid(hp_awvalid), .hp_awready(hp_awready), .hp_wdata(hp_wdata), .hp_wstrb(hp_wstrb),
		.hp_wlast(hp_wlast), .hp_wvalid(hp_wvalid), .hp_wready(hp_wready), .hp_bresp(hp_bresp),
		.hp_bvalid(hp_bvalid), .hp_bready(hp_bready), .irq(irq), .pts_now(pts_now),
		.ext_st(st), .ext_clr(st_clr));
endmodule
