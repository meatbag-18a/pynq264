// Raw BSCANE2 (USER<CHAIN>) TAP signals, for data registers built in
// generic RTL (aud_jtag). TCK-domain logic uses `tck`; drive `tdo` from a
// register clocked by it.
module xil_bscan_port #(
	parameter integer CHAIN = 2
) (
	output wire tck,
	output wire tdi,
	output wire sel,
	output wire capture,
	output wire shift,
	output wire update,
	input  wire tdo
);
	BSCANE2 #(.JTAG_CHAIN(CHAIN)) bs (
		.CAPTURE(capture), .DRCK(), .RESET(), .RUNTEST(), .SEL(sel),
		.SHIFT(shift), .TCK(tck), .TDI(tdi), .TMS(), .UPDATE(update), .TDO(tdo)
	);
endmodule
