// HDMI transmit PHY: three data lanes and the clock lane, each an
// OSERDESE2 10:1 pair into a TMDS_33 OBUFDS. The clock lane sends
// 0000011111 (one pixel clock period per symbol).
//
// OREG = 1 (default) adds one clk_x1 register stage in front of the
// serialisers (the 30 data bits and rst; one clk_x1 of fixed latency). The rst
// stage asserts asynchronously and releases on clk_x1 (tx-D). The
// hop into the OSERDESE2 D and RST pins is not timed by nextpnr (its chipdb
// has no OSERDESE2 arcs: docs/phases/data/tx-C.md), so it is kept short by
// placement instead: these flip-flops drive only the OSERDESes, and the P&R
// puts them next to the OLOGIC sites with a soft region on their net names,
// `-o region=b.txp.oreg_:176,16,176,35` (HDMI OUT, bank 35). The hop from the
// repeater register to this stage is fabric to fabric and timed (clk_x1).
// `keep` holds the oreg_* names through synthesis (without it yosys names
// these nets b.txp.l0.d etc. and the prefix matches nothing); the prefix
// matches these 31 flops and nothing else (the repeater's flops drive
// b.txp.q0..2, rx_rst_ctrl's drives b.txp.rst). In a design without other
// regions add `-o region=b.:none`, or neighbour voting pulls in the tx reset
// synchroniser (mode A's `b.` region labels it already).
module hdmi_tx_phy #(
	parameter integer OREG = 1
) (
	input  wire       clk_x5,
	input  wire       clk_x1,
	input  wire       rst,       // synchronous to clk_x1
	input  wire [9:0] q0, q1, q2,
	output wire       clk_p, clk_n,
	output wire [2:0] d_p, d_n
);
	(* keep, shreg_extract = "no" *) reg [9:0] oreg_q0, oreg_q1, oreg_q2;
	(* keep, shreg_extract = "no" *) reg       oreg_rst;
	generate if (OREG) begin : oreg
		always @(posedge clk_x1) begin
			oreg_q0  <= q0;
			oreg_q1  <= q1;
			oreg_q2  <= q2;
		end
		// rst asserts asynchronously (the OSERDES reset must not wait for clk_x1: with TX_BUFIO the
		// BUFR stops clk_x1 during an MMCM restart while the BUFIO's CLK may still toggle) and is
		// released synchronously, one clk_x1 after rst
		always @(posedge clk_x1 or posedge rst)
			if (rst)
				oreg_rst <= 1'b1;
			else
				oreg_rst <= 1'b0;
	end else begin : direct
		always @* begin
			oreg_q0  = q0;
			oreg_q1  = q1;
			oreg_q2  = q2;
			oreg_rst = rst;
		end
	end endgenerate

	wire [3:0] s;
	xil_oserdes10 l0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(oreg_rst), .d(oreg_q0), .q(s[0]));
	xil_oserdes10 l1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(oreg_rst), .d(oreg_q1), .q(s[1]));
	xil_oserdes10 l2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(oreg_rst), .d(oreg_q2), .q(s[2]));
	xil_oserdes10 lc (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(oreg_rst), .d(10'b0000011111), .q(s[3]));
	xil_tmds_obuf b0 (.i(s[0]), .o_p(d_p[0]), .o_n(d_n[0]));
	xil_tmds_obuf b1 (.i(s[1]), .o_p(d_p[1]), .o_n(d_n[1]));
	xil_tmds_obuf b2 (.i(s[2]), .o_p(d_p[2]), .o_n(d_n[2]));
	xil_tmds_obuf bc (.i(s[3]), .o_p(clk_p),  .o_n(clk_n));
endmodule
