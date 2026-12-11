// User JTAG data register on BSCANE2 (USER<CHAIN>). On Capture-DR the
// shift register loads `status`; bits shift out LSB first on TDO. On
// Update-DR the bits shifted in are latched to `ctrl` (TCK domain:
// synchronise before use). Read with tools/jtag/pynq_jtag.py.
module xil_bscan #(
	parameter integer CHAIN = 1,
	parameter integer W     = 256
) (
	input  wire [W-1:0] status,
	output reg  [W-1:0] ctrl,
	output reg          ctrl_toggle   // flips on every Update-DR
);
	wire tck, tdi, sel, capture, shift, update, reset;
	reg  [W-1:0] sr;
	BSCANE2 #(.JTAG_CHAIN(CHAIN)) bs (
		.CAPTURE(capture), .DRCK(), .RESET(reset), .RUNTEST(), .SEL(sel),
		.SHIFT(shift), .TCK(tck), .TDI(tdi), .TMS(), .UPDATE(update), .TDO(sr[0])
	);
	initial begin
		ctrl = {W{1'b0}};
		ctrl_toggle = 1'b0;
	end
	always @(posedge tck) begin
		if (sel && capture)
			sr <= status;
		else if (sel && shift)
			sr <= {tdi, sr[W-1:1]};
	end
	always @(posedge tck)
		if (sel && update) begin
			ctrl <= sr;
			ctrl_toggle <= ~ctrl_toggle;
		end
endmodule
