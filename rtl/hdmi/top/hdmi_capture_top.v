// Phase 5 capture top: hdmi_passthrough_top (bit-exact repeater, audio decode, EDID proxy)
// plus the PS7 and the capture engine: decoded audio -> audio FIFO -> S_AXI_HP0 -> DDR ring +
// index FIFO for sw/pump (docs/capture-interface.md). JTAG USER1/USER2 status as before.
// Board test without software: jtag/bringup.sh capture (jtag/capture.tcl).
module hdmi_capture_top (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb
);
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1), .CAPTURE(1)) b (.*,
		.clk_core(), .clk_core_locked(), .vid_clk(), .vid_rst(), .vid_tap(), .vid_mode(),
		// CAPTURE = 2 ports and the AVI fields: not used here
		.cap_clk(1'b0), .cap_valid(), .cap_data(), .cap_ready(1'b0), .pts_gray(), .gp0_st(),
		.gp0_st_clr(1'b0), .vid_avi(), .ps_clk());
endmodule
