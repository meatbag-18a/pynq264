module tx_clock_ctrl_tb #(parameter integer INIT_CLASS = 1, parameter PRIM = "PLL", parameter MMCM_BW = "LOW") (
	input  wire        clk, rst,
	input  wire [31:0] tmds_khz,
	input  wire        rx_valid, locked_async,
	output wire        pll_rst,
	output wire [6:0]  daddr, output wire [15:0] di, input wire [15:0] dout,
	output wire        den, dwe, input wire drdy,
	output wire        tx_ok, output wire [1:0] cls, output wire locked,
	output wire [7:0]  relocks, reprograms, output wire drp_error
);
	tx_clock_ctrl #(.CLK_MHZ(125), .LOCK_MS(1), .LOSS_US(100), .TICK_US(20), .INIT_CLASS(INIT_CLASS),
		.PRIM(PRIM), .MMCM_BW(MMCM_BW)) dut (.*);
endmodule
