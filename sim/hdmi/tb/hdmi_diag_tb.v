// Bench for rtl/hdmi/hdmi_diag.v: sysclk 125 MHz with a scaled time base (CLK_HZ = 500 kHz:
// a 16 us tick = 8 clocks, a "second" = 500,000 clocks), the BSCANE2 below driven by the test.
module hdmi_diag_tb (
	input  wire sink_hpd, sink_q, drop_sink, drop_kick, drop_replug, lk_low, resync, btn0, btn2,
	input  wire s_valid, lanes_locked, rx_rst, tx_rst, clk_ok,
	input  wire tck, jsel, jcapture, jshift, jupdate, jtdi,
	output wire jtdo,
	output wire [3:0] modes,
	output reg  clk = 1'b0
);
	always #4000 clk = ~clk;
	hdmi_diag #(.CLK_HZ(500000), .MODES0(4'b0111), .QUAL_MS(99)) dut (.clk(clk), .modes(modes),
		.sink_hpd(sink_hpd), .sink_q(sink_q), .drop_sink(drop_sink), .drop_kick(drop_kick),
		.drop_replug(drop_replug), .lk_low(lk_low), .resync(resync), .btn0(btn0), .btn2(btn2),
		.s_valid(s_valid), .lanes_locked(lanes_locked), .rx_rst(rx_rst), .tx_rst(tx_rst), .clk_ok(clk_ok));
	assign jtdo = dut.j.bs.sr[0];
endmodule

// BSCANE2 stand-in: the TAP signals come from the bench top
module BSCANE2 #(parameter integer JTAG_CHAIN = 1) (
	output wire CAPTURE, DRCK, RESET, RUNTEST, SEL, SHIFT, TCK, TDI, TMS, UPDATE,
	input  wire TDO
);
	assign CAPTURE = hdmi_diag_tb.jcapture;
	assign SEL = hdmi_diag_tb.jsel;
	assign SHIFT = hdmi_diag_tb.jshift;
	assign UPDATE = hdmi_diag_tb.jupdate;
	assign TCK = hdmi_diag_tb.tck;
	assign TDI = hdmi_diag_tb.jtdi;
	assign {DRCK, RESET, RUNTEST, TMS} = 4'b0000;
endmodule
