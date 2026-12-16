// Bench wrapper for rtl/hdmi/rx_rst_ctrl.v: sysclk 125 MHz, rx1 148.5 MHz (ps timescale).
module rx_rst_ctrl_tb (
	input  wire locked_raw, cls_valid, idc_rdy, lockf, txsplit, txresync,
	output wire rx_rst, tx_rst, lk_low, resync,
	output reg  sysclk = 1'b0,
	output reg  rx1 = 1'b0
);
	always #4000 sysclk = ~sysclk;
	always #3367 rx1 = ~rx1;
	rx_rst_ctrl dut (.sysclk(sysclk), .rx1(rx1), .locked_raw(locked_raw), .cls_valid(cls_valid),
		.idc_rdy(idc_rdy), .lockf(lockf), .txsplit(txsplit), .txresync(txresync),
		.rx_rst(rx_rst), .tx_rst(tx_rst), .lk_low(lk_low), .resync(resync));
endmodule
