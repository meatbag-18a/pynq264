// BUFIO: the I/O clock buffer of one bank (drives only the ILOGIC/OLOGIC of its bank). Its input
// must come from a clock-capable pin of that bank or from the bank's CMT MMCM CLKOUT0..3 (the
// PERF lines; a PLLE2 output cannot reach it: docs/phases/data/tx-D.md §1).
module xil_bufio (input wire i, output wire o);
	BUFIO b (.I(i), .O(o));
endmodule
