// Open-drain style bidirectional pin: drives low when oe_low is 1, else Z.
module xil_iobuf_od (inout wire pad, input wire oe_low, output wire i);
	IOBUF b (.IO(pad), .I(1'b0), .T(~oe_low), .O(i));
endmodule
