// HDMI OUT serialiser clocks on BUFIO + BUFR (docs/phases/data/tx-D.md, hdmi_tx_clk BUFIO = 1).
//
// x5 (the bank-35 MMCM's CLKOUT0, unbuffered, 5 x the pixel clock) drives
//   - a BUFIO: tx5, the OSERDES CLK of all four HDMI OUT lanes (bank 35's I/O clock network), and
//   - a BUFR with BUFR_DIVIDE 5: tx1, the OSERDES CLKDIV and every tx1 flip-flop (tx_cdc's read
//     side, hdmi_tx_phy's OREG stage, the reset synchroniser below). A BUFR reaches only its own
//     clock region (X1Y2), so all tx1 cells must be placed there.
// Both come from the same source through matched dedicated paths, so a CLKDIV rising edge
// coincides with a CLK rising edge (the 7-series OSERDES clocking scheme for BUFIO / BUFR).
//
// Sequencing (tx_ok from tx_clock_ctrl, sysclk: the MMCM is configured and LOCKED):
//   tx_ok 0 -> the BUFR's CLR is asserted (its output stops low, the /5 divider is cleared) and the
//             reset synchroniser asserts tx_rst at once (asynchronously): no tx1 edge reaches the
//             fabric or the OSERDESes while the MMCM is in reset, being reprogrammed over the DRP
//             or not yet locked (its output is not guaranteed clean before LOCKED).
//   tx_ok 1 -> CLR is released (the divider starts on a locked clock; its first rising edge is on
//             an x5 rising edge), then tx_rst is released synchronously to tx1 after N tx1 clocks,
//             so the OSERDES RST ends synchronously to a running CLKDIV, as UG471 asks.
//   A LOCKED glitch shorter than tx_clock_ctrl's LOSS_US keeps tx_ok, CLR and tx_rst as they are
//   (the TX keeps running, as with tx-B's PLL).
// clr = ~tx_ok, straight from tx_clock_ctrl's tx_ok flop (no other logic in front of the CLR pin).
// tx_clock_ctrl drops tx_ok one sysclk before it asserts the MMCM's reset (S_RUN -> S_PULSE) and
// raises it only after the synchronised LOCKED, so CLR is up before the MMCM output can stop or
// misbehave and comes down only on a locked clock. The BUFR's CE is tied high (xil_bufr).
module tx_bufio_clk #(
	parameter integer N   = 16,
	parameter         DIV = "5",        // benches: a wrong divider for a broken variant
	parameter integer USE_CLR = 1       // benches: 0 = BUFR CLR tied low (broken variant)
) (
	input  wire x5,                     // MMCM CLKOUT0 (unbuffered)
	input  wire tx_ok,                  // sysclk
	output wire tx5,                    // BUFIO
	output wire tx1,                    // BUFR / 5
	output wire tx_rst                  // tx1: asynchronous assert, release after N tx1 clocks
);
	wire clr = ~tx_ok;
	xil_bufio bio (.i(x5), .o(tx5));
	xil_bufr #(.DIVIDE(DIV)) br (.i(x5), .clr(USE_CLR ? clr : 1'b0), .o(tx1));
	reset_sync #(.N(N)) trs (.clk(tx1), .arst(clr), .rst(tx_rst));
endmodule
