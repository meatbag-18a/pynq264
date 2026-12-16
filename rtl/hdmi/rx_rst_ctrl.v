// Resets of the recovered-clock domain (docs/phases/03-dropout-survey.md §7, F2/F3).
//
// Before: rx_rst = reset_sync(~LOCKED | ~idc_rdy) on the raw RX MMCM LOCKED, and the TX
// serialisers took the same reset, so any LOCKED glitch (even nanoseconds) stopped the TMDS
// clock to the sink and forced a full eye re-scan (~15 ms of blanking).
//
// Mode bits (sysclk registers from hdmi_diag; static, changed only by a JTAG command):
//   lockf    the lock condition for both resets is the clock supervisor's cls_valid
//            (rx_clock_ctrl: low in the same sysclk clock as every MMCM reset or DRP
//            reprogramming, and after a lock loss of > 1 ms) instead of the raw LOCKED.
//            A shorter LOCKED low resets nothing; it is still seen (lk_low) and counted.
//   txsplit  the TX serialisers get their own reset from the lock condition only, so an
//            IDELAYCTRL (or msys) loss resets only the receive side; the repeater then
//            sends blanking control tokens with the TMDS clock running.
//   txresync after a LOCKED low that lockf filtered, a short TX-only reset (16 clocks of
//            clk_x1, ~0.1 us without the TMDS clock) to realign the OSERDES 10:1 dividers.
// All mode bits 0: rx_rst and tx_rst are exactly the old reset.
//
// lk_low (sysclk level, for hdmi_diag): high while LOCKED is low, from an asynchronously
// set flop, so a glitch of any length shows as at least one sysclk clock.
module rx_rst_ctrl (
	input  wire sysclk,
	input  wire rx1,          // recovered pixel clock
	input  wire locked_raw,   // RX MMCM LOCKED (asynchronous)
	input  wire cls_valid,    // rx_clock_ctrl (sysclk register)
	input  wire idc_rdy,      // IDELAYCTRL ready (asynchronous)
	input  wire lockf,
	input  wire txsplit,
	input  wire txresync,
	output wire rx_rst,       // rx1 domain: asynchronous assert, synchronous release
	output wire tx_rst,
	output wire lk_low,       // sysclk: LOCKED low (stretched to >= 1 sysclk clock)
	output reg  resync = 1'b0 // sysclk: a txresync pulse
);
	// LOCKED-low catcher: set while LOCKED is low, cleared by the first sysclk edge after
	reg lk_c = 1'b1;
	always @(posedge sysclk or negedge locked_raw)
		if (!locked_raw) lk_c <= 1'b1;
		else             lk_c <= 1'b0;
	sync_bits sl (.clk(sysclk), .d(lk_c), .q(lk_low));
	reg lk_low_d = 1'b1;
	always @(posedge sysclk) begin
		lk_low_d <= lk_low;
		// the glitch ended while the supervisor kept the lock valid
		resync   <= txresync && lockf && lk_low_d && !lk_low && cls_valid;
	end

	wire lock_bad = lockf ? ~cls_valid : ~locked_raw;
	wire rx_arst  = lock_bad | ~idc_rdy;
	wire tx_arst  = (txsplit ? lock_bad : rx_arst) | resync;
	reset_sync rrs (.clk(rx1), .arst(rx_arst), .rst(rx_rst));
	reset_sync trs (.clk(rx1), .arst(tx_arst), .rst(tx_rst));
endmodule
