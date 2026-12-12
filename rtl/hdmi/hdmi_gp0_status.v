// Bring-up status for builds without the JTAG chains (hdmi_rx_board DEBUG = 0, STATUS_GP0 = 1):
// four 32-bit words of lock, mode and error flags, read through the capture engine's GP0
// registers (rtl/ps7/cap_audio.v EXT_ST: HDMI_ST 0x58, HDMI_MODE 0x5C, HDMI_TOTAL 0x60,
// HDMI_CLK 0x64; docs/capture-interface.md). Nothing here feeds the repeater.
//
// `st` is NOT in one clock domain: every bit is a level that changes rarely (lock flags, the
// mode detector's measurements, the clock supervisor's kHz count), from clk_px or the
// system clock. cap_audio synchronises each bit into FCLK0 on its own, so a multi-bit
// field can be read torn while it changes: read twice and compare (as hdmi_status.py does).
//
//   st[31:0]    HDMI_ST   [7:0]   flags {interlaced, hpd_out, sink_hpd, tap_hdmi, s_valid
//                                 (deskew locked), idc_rdy, rx_locked (RX MMCM), rx_cls_valid}
//                         [10:8]  lane_locked   [11] v_pol   [12] h_pol
//                         [14:13] RX clock class   [15] drp_error
//                                 (bits 15:0 = bits 55:40 of the USER1 status register)
//                         [16]    err_last: invalid TMDS symbols in the last full second (LED3)
//                         [17]    err_sticky: an invalid symbol since the last clear
//                                 (BTN1, RX reset, or a write to HDMI_ST)
//                         [18]    core_locked (msys MMCM: 200 MHz and clk_core)
//                         [23:19] 0   [31:24] 8'h01: layout version (0 = no status words)
//   st[63:32]   HDMI_MODE [12:0] h_active   [27:16] v_active
//   st[95:64]   HDMI_TOTAL [12:0] h_total   [27:16] v_total
//   st[127:96]  HDMI_CLK  [17:0] TMDS clock in kHz
module hdmi_gp0_status (
	input  wire         clk_px,
	input  wire         rst_px,
	input  wire         clr_px,       // BTN1: clear err_sticky
	input  wire         clr_tog,      // toggles (any clock) on a write to HDMI_ST: clear err_sticky
	input  wire         err_any,      // clk_px: an invalid symbol in this clock (hdmi_rx_core)
	input  wire         err_last,     // clk_px: LED3's "errors in the last second"
	input  wire [7:0]   flags,
	input  wire [2:0]   lane_locked,
	input  wire         v_pol, h_pol,
	input  wire [1:0]   rx_cls,
	input  wire         drp_error,
	input  wire         core_locked,
	input  wire [12:0]  h_active, h_total,
	input  wire [11:0]  v_active, v_total,
	input  wire [17:0]  rx_khz,
	output wire [127:0] st
);
	localparam [7:0] LAYOUT = 8'h01;

	wire tog_s;
	sync_bits sc (.clk(clk_px), .d(clr_tog), .q(tog_s));
	reg tog_d = 1'b0, err_sticky = 1'b0;
	always @(posedge clk_px) begin
		tog_d <= tog_s;
		// an error in the clearing clock is kept
		if (err_any)
			err_sticky <= 1'b1;
		else if (rst_px || clr_px || tog_s != tog_d)
			err_sticky <= 1'b0;
	end

	assign st[31:0]   = {LAYOUT, 5'd0, core_locked, err_sticky, err_last,
	                     drp_error, rx_cls, h_pol, v_pol, lane_locked, flags};
	assign st[63:32]  = {4'd0, v_active, 3'd0, h_active};
	assign st[95:64]  = {4'd0, v_total, 3'd0, h_total};
	assign st[127:96] = {14'd0, rx_khz};
endmodule
