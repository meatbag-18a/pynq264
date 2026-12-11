// Phase 1, 720p60 variant (first bring-up step).
module hdmi_tx_720p_top (
	input  wire       sysclk,
	input  wire       hdmi_out_hpd,
	output wire       hdmi_out_clk_p, hdmi_out_clk_n,
	output wire [2:0] hdmi_out_data_p, hdmi_out_data_n,
	output wire [3:0] led
);
	hdmi_tx_top #(.P720(1)) t (.sysclk(sysclk), .hdmi_out_hpd(hdmi_out_hpd),
		.hdmi_out_clk_p(hdmi_out_clk_p), .hdmi_out_clk_n(hdmi_out_clk_n),
		.hdmi_out_data_p(hdmi_out_data_p), .hdmi_out_data_n(hdmi_out_data_n), .led(led));
endmodule
