module rx_clock_ctrl_tb #(
	parameter MMCM_BW = "OPTIMIZED"
) (
	input  wire        clk, rst, tclk_tog, locked_async,
	output wire        mmcm_rst,
	output wire [6:0]  daddr, output wire [15:0] di, input wire [15:0] dout,
	output wire        den, dwe, input wire drdy,
	output wire [31:0] tmds_khz, output wire [1:0] cls, output wire cls_valid, locked,
	output wire [7:0]  reprograms, relocks, output wire drp_error
);
	rx_clock_ctrl #(.CLK_MHZ(125), .WIN_US(20), .LOCK_MS(1), .INIT_CLASS(0), .MMCM_BW(MMCM_BW)) dut (.*);
endmodule
