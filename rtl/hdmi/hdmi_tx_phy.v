// HDMI transmit PHY: three data lanes and the clock lane, each an
// OSERDESE2 10:1 pair into a TMDS_33 OBUFDS. The clock lane sends
// 0000011111 (one pixel clock period per symbol).
//
// OREG = 1 (default) adds one clk_x1 register stage in front of the
// serialisers (the 30 data bits and rst; one clk_x1 of fixed latency). The
// hop into the OSERDESE2 D and RST pins is not timed by nextpnr (its chipdb
// has no OSERDESE2 arcs: docs/phases/data/tx-C.md), so it is kept short by
// placement instead: these flip-flops drive only the OSERDESes, and the P&R
// puts them next to the OLOGIC sites with a soft region on their names,
// `-o region=b.txp.oreg:176,16,176,35` (HDMI OUT, bank 35). The hop from the
// repeater register to this stage is fabric to fabric and timed (clk_x1).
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
	wire [9:0] d0, d1, d2;
	wire       srst;
	generate if (OREG) begin : oreg
		(* shreg_extract = "no" *) reg [9:0] r0, r1, r2;
		(* shreg_extract = "no" *) reg       rr;
		always @(posedge clk_x1) begin
			r0 <= q0;
			r1 <= q1;
			r2 <= q2;
			rr <= rst;
		end
		assign d0 = r0;
		assign d1 = r1;
		assign d2 = r2;
		assign srst = rr;
	end else begin : direct
		assign d0 = q0;
		assign d1 = q1;
		assign d2 = q2;
		assign srst = rst;
	end endgenerate

	wire [3:0] s;
	xil_oserdes10 l0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(srst), .d(d0), .q(s[0]));
	xil_oserdes10 l1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(srst), .d(d1), .q(s[1]));
	xil_oserdes10 l2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(srst), .d(d2), .q(s[2]));
	xil_oserdes10 lc (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(srst), .d(10'b0000011111), .q(s[3]));
	xil_tmds_obuf b0 (.i(s[0]), .o_p(d_p[0]), .o_n(d_n[0]));
	xil_tmds_obuf b1 (.i(s[1]), .o_p(d_p[1]), .o_n(d_n[1]));
	xil_tmds_obuf b2 (.i(s[2]), .o_p(d_p[2]), .o_n(d_n[2]));
	xil_tmds_obuf bc (.i(s[3]), .o_p(clk_p),  .o_n(clk_n));
endmodule
