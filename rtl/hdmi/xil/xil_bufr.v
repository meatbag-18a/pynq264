// BUFR: regional clock buffer with an optional divider ("BYPASS", "1".."8"). It drives the
// fabric, ILOGIC and OLOGIC of its own clock region only. clr (asynchronous, active high) holds
// the output low and resets the divider; with a divider, the output's rising edges then line up
// with a rising edge of the input after release, which is what makes a BUFIO + BUFR pair from the
// same source a phase-aligned OSERDES CLK / CLKDIV pair. ce is tied high here.
module xil_bufr #(
	parameter DIVIDE = "BYPASS"
) (
	input  wire i,
	input  wire clr,
	output wire o
);
	BUFR #(.BUFR_DIVIDE(DIVIDE), .SIM_DEVICE("7SERIES")) b (.I(i), .CE(1'b1), .CLR(clr), .O(o));
endmodule
