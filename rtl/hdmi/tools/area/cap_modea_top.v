// Area only (cap_area.sh with EXTRA=rtl/hdmi/tools/area/cap_modea_top.v, top cap_modea_top):
// the capture design as mode A builds it, i.e. hdmi_capture_top with DEBUG = 0 and
// MSYS_CORE = 1, plus the kept video-tap sink that stands in for the colour converter (as
// in rtl/top/mode_a_draft_top.v), without the encoder core.
module cap_modea_top (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb
);
	wire vclk;
	wire [27:0] vtap;
	wire [52:0] vmode;
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(1), .DEBUG(0), .MSYS_CORE(1)) b (.*,
		.clk_core(), .clk_core_locked(), .vid_clk(vclk), .vid_rst(), .vid_tap(vtap), .vid_mode(vmode),
		// CAPTURE = 2 ports and the AVI fields: not used here
		.cap_clk(1'b0), .cap_valid(), .cap_data(), .cap_ready(1'b0), .pts_gray(), .gp0_st(),
		.gp0_st_clr(1'b0), .vid_avi(), .ps_clk());
	(* keep *) reg [27:0] vtap_sink = 28'd0;
	(* keep *) reg [52:0] vmode_sink = 53'd0;
	always @(posedge vclk) begin
		vtap_sink  <= vtap;
		vmode_sink <= vmode;
	end
endmodule
