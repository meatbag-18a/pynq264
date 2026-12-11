module oserdes_tb (input wire clk_x5, input wire clk_x1, input wire rst, input wire [9:0] d, output wire q);
	xil_oserdes10 dut (.clk_x5(clk_x5), .clk_x1(clk_x1), .rst(rst), .d(d), .q(q));
endmodule
