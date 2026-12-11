// TMDS_33 differential output buffer (IOSTANDARD set in the XDC).
module xil_tmds_obuf (input wire i, output wire o_p, output wire o_n);
	OBUFDS ob (.I(i), .O(o_p), .OB(o_n));
endmodule
