// IDELAYCTRL with its 200 MHz reference. nextpnr replicates it per bank.
module xil_idelayctrl (
	input  wire refclk,
	input  wire rst,
	output wire rdy
);
	IDELAYCTRL ctl (.REFCLK(refclk), .RST(rst), .RDY(rdy));
endmodule
