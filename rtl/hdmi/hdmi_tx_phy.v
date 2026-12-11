// HDMI transmit PHY: three data lanes and the clock lane, each an
// OSERDESE2 10:1 pair into a TMDS_33 OBUFDS. The clock lane sends
// 0000011111 (one pixel clock period per symbol).
module hdmi_tx_phy (
	input  wire       clk_x5,
	input  wire       clk_x1,
	input  wire       rst,       // synchronous to clk_x1
	input  wire [9:0] q0, q1, q2,
	output wire       clk_p, clk_n,
	output wire [2:0] d_p, d_n
);
	wire [3:0] s;
	xil_oserdes10 l0 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q0), .q(s[0]));
	xil_oserdes10 l1 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q1), .q(s[1]));
	xil_oserdes10 l2 (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(q2), .q(s[2]));
	xil_oserdes10 lc (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(10'b0000011111), .q(s[3]));
	xil_tmds_obuf b0 (.i(s[0]), .o_p(d_p[0]), .o_n(d_n[0]));
	xil_tmds_obuf b1 (.i(s[1]), .o_p(d_p[1]), .o_n(d_n[1]));
	xil_tmds_obuf b2 (.i(s[2]), .o_p(d_p[2]), .o_n(d_n[2]));
	xil_tmds_obuf bc (.i(s[3]), .o_p(clk_p),  .o_n(clk_n));
endmodule
