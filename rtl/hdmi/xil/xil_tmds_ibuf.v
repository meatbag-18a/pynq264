// TMDS_33 differential input buffer (IOSTANDARD set in the XDC).
module xil_tmds_ibuf (input wire i_p, input wire i_n, output wire o);
	IBUFDS ib (.I(i_p), .IB(i_n), .O(o));
endmodule

// Differential input with both outputs. o_b (the N leg) only anchors the
// slave ISERDESE2 of a 1:10 pair: the pinned nextpnr-xilinx places a slave
// ISERDESE2 by its D input, so it must be driven from the N-side pad.
module xil_tmds_ibuf_diffout (input wire i_p, input wire i_n, output wire o, output wire o_b);
	IBUFDS_DIFF_OUT ib (.I(i_p), .IB(i_n), .O(o), .OB(o_b));
endmodule
