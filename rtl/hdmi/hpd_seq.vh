// Source (HDMI IN) HPD sequencing, sysclk domain. Included by hdmi_rx_board
// (and by sim/hdmi/tb/hpd_seq_tb.v, so the bench runs this exact code).
// Expects in scope: sysclk; hpd_kick, sink_hpd, edid_hold, edid_replug
// (wires); parameters PASSTHROUGH, HPD_CFG_LOW, HPD_DROP, HPD_AUTOKICK,
// HPD_AUTOKICK_GAP. Declares sink_hpd_d, hpd_low, hpd_out, hpd_autokick.
//
// Source HPD: low HPD_CFG_LOW clocks after configuration (1 s), then high;
// dropped for HPD_DROP (200 ms) on BTN2 / JTAG, (PASSTHROUGH) whenever the
// HDMI OUT HPD pin changes (any polarity), and on `edid_replug`;
// `edid_hold` keeps it low until the proxied EDID is in place.
// HPD_AUTOKICK (0 = off, the old behaviour): that many extra HPD_DROP drops
// after configuration, each once the source HPD has been high for
// HPD_AUTOKICK_GAP clocks in a row -- an automatic BTN2. Cold power-up with
// the AMD source: the first HPD rise after configuration is not acted on
// (1 s low did not help), a later 200 ms drop is (docs/todo-results.md "H").
reg sink_hpd_d = 0;
reg [26:0] hpd_low = HPD_CFG_LOW;     // 1 s; HPD_CFG_LOW and HPD_DROP < 2^27
reg hpd_out = 0;
wire hpd_autokick;
always @(posedge sysclk) begin
	sink_hpd_d <= sink_hpd;
	if (hpd_kick || (PASSTHROUGH && sink_hpd != sink_hpd_d) || edid_replug || hpd_autokick)
		hpd_low <= HPD_DROP;          // 200 ms
	else if (hpd_low != 0)
		hpd_low <= hpd_low - 27'd1;
	hpd_out <= (hpd_low == 0) && !edid_hold;
end
generate if (HPD_AUTOKICK != 0) begin : hak
	localparam integer AKW = $clog2(HPD_AUTOKICK_GAP + 1);
	reg [AKW-1:0] ak_t = 0;
	reg [3:0]     ak_n = 0;
	reg           ak_k = 1'b0;
	always @(posedge sysclk) begin
		ak_k <= 1'b0;
		if (!hpd_out) ak_t <= 0;
		else if (ak_n != HPD_AUTOKICK) begin
			if (ak_t == HPD_AUTOKICK_GAP - 1) begin
				ak_k <= 1'b1; ak_n <= ak_n + 4'd1; ak_t <= 0;
			end else ak_t <= ak_t + 1'b1;
		end
	end
	assign hpd_autokick = ak_k;
end else begin : nak
	assign hpd_autokick = 1'b0;
end endgenerate
