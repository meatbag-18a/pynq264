// Phase 2 bitstream: receive + decode (15-240 MHz pixel clock), DVI re-encode on HDMI OUT.
module hdmi_rx_top (
	input wire sysclk, input wire hdmi_in_clk_p, hdmi_in_clk_n, input wire [2:0] hdmi_in_data_p, hdmi_in_data_n,
	output wire hdmi_in_hpd, inout wire hdmi_in_scl, inout wire hdmi_in_sda, input wire hdmi_out_hpd,
	inout wire hdmi_out_scl, hdmi_out_sda,
	output wire hdmi_out_clk_p, hdmi_out_clk_n, output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	input wire [3:0] btn, output wire [3:0] led, output wire [5:0] rgb
);
	hdmi_rx_board #(.PASSTHROUGH(0)) b (.*,
		.clk_core(), .clk_core_locked(), .vid_clk(), .vid_rst(), .vid_tap(), .vid_mode());
endmodule
