module xil_bufg (input wire i, output wire o);
	BUFG b (.I(i), .O(o));
endmodule
