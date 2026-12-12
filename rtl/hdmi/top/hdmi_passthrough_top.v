// Phase 3/4 bitstream: bit-exact repeater + capture tap (15-240 MHz pixel clock),
// with the Phase 4 audio capture (hdmi_audio, JTAG USER2) on the tap, and the
// EDID proxy (monitor EDID on HDMI OUT -> filtered -> HDMI IN).
module hdmi_passthrough_top (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb
);
	// HPD_AUTOKICK (default 0, off): set to 1 for one automatic 200 ms source-HPD drop
	// 4 s after the source HPD first goes high. Cold power-up fix candidate, unused
	// while the cold-start issue does not reproduce (docs/todo-results.md "H").
	hdmi_rx_board #(.PASSTHROUGH(1), .AUDIO(1), .EDID_PROXY(1)) b (.*,
		.clk_core(), .clk_core_locked(), .vid_clk(), .vid_rst(), .vid_tap(), .vid_mode());
endmodule
