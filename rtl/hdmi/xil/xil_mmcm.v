// MMCME2_ADV with internal feedback and up to three outputs (unbuffered;
// put each through xil_bufg). Fvco = Fin * MULT_F / DIVCLK must be
// 600..1200 MHz on a -1 part; Fout_n = Fvco / DIVn. Only CLKOUT0 may be
// fractional. rst is asynchronous and must be pulsed after CLKIN returns.
// The DRP port (dclk domain) reconfigures it at run time (mmcm_drp.v); tie den/dwe low if unused.
// BANDWIDTH: OPTIMIZED (= HIGH's loop filter in the open flow), HIGH or LOW; a DRP-reprogrammed
// MMCM must be given the same setting as its DRP table (mmcm_drp MMCM_BW).
// LOC_X1Y2 = 1 pins it to MMCME2_ADV_X1Y2, the CMT of bank 35's clock region (HDMI OUT), through the
// cell's LOC attribute (nextpnr's preplace_clocking): only that MMCM's CLKOUT0..3 reach bank 35's
// BUFIO / BUFR (docs/phases/data/tx-D.md).
module xil_mmcm #(
	parameter real    CLKIN_PERIOD = 8.0,
	parameter integer DIVCLK       = 1,
	parameter real    MULT_F       = 8.0,
	parameter real    DIV0_F       = 8.0,
	parameter integer DIV1         = 8,
	parameter integer DIV2         = 8,
	parameter         BANDWIDTH    = "OPTIMIZED",
	parameter integer LOC_X1Y2     = 0
) (
	input  wire clkin,
	input  wire rst,
	output wire clk0,
	output wire clk1,
	output wire clk2,
	output wire locked,
	input  wire        dclk,
	input  wire        den,
	input  wire        dwe,
	input  wire [6:0]  daddr,
	input  wire [15:0] di,
	output wire [15:0] dout,
	output wire        drdy
);
	wire fb;
	generate if (LOC_X1Y2) begin : loc
		(* LOC = "MMCME2_ADV_X1Y2" *)
		MMCME2_ADV #(
			.BANDWIDTH(BANDWIDTH), .COMPENSATION("INTERNAL"),
			.CLKIN1_PERIOD(CLKIN_PERIOD), .DIVCLK_DIVIDE(DIVCLK),
			.CLKFBOUT_MULT_F(MULT_F), .CLKFBOUT_PHASE(0.0),
			.CLKOUT0_DIVIDE_F(DIV0_F), .CLKOUT0_PHASE(0.0), .CLKOUT0_DUTY_CYCLE(0.5),
			.CLKOUT1_DIVIDE(DIV1), .CLKOUT1_PHASE(0.0), .CLKOUT1_DUTY_CYCLE(0.5),
			.CLKOUT2_DIVIDE(DIV2), .CLKOUT2_PHASE(0.0), .CLKOUT2_DUTY_CYCLE(0.5),
			.STARTUP_WAIT("FALSE")
		) mmcm (
			.CLKIN1(clkin), .CLKIN2(1'b0), .CLKINSEL(1'b1),
			.CLKFBIN(fb), .CLKFBOUT(fb), .CLKFBOUTB(),
			.CLKOUT0(clk0), .CLKOUT0B(), .CLKOUT1(clk1), .CLKOUT1B(),
			.CLKOUT2(clk2), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
			.CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
			.LOCKED(locked), .CLKINSTOPPED(), .CLKFBSTOPPED(),
			.PWRDWN(1'b0), .RST(rst),
			.DADDR(daddr), .DCLK(dclk), .DEN(den), .DI(di), .DO(dout), .DRDY(drdy), .DWE(dwe),
			.PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE()
		);
	end else begin : noloc
		MMCME2_ADV #(
			.BANDWIDTH(BANDWIDTH), .COMPENSATION("INTERNAL"),
			.CLKIN1_PERIOD(CLKIN_PERIOD), .DIVCLK_DIVIDE(DIVCLK),
			.CLKFBOUT_MULT_F(MULT_F), .CLKFBOUT_PHASE(0.0),
			.CLKOUT0_DIVIDE_F(DIV0_F), .CLKOUT0_PHASE(0.0), .CLKOUT0_DUTY_CYCLE(0.5),
			.CLKOUT1_DIVIDE(DIV1), .CLKOUT1_PHASE(0.0), .CLKOUT1_DUTY_CYCLE(0.5),
			.CLKOUT2_DIVIDE(DIV2), .CLKOUT2_PHASE(0.0), .CLKOUT2_DUTY_CYCLE(0.5),
			.STARTUP_WAIT("FALSE")
		) mmcm (
			.CLKIN1(clkin), .CLKIN2(1'b0), .CLKINSEL(1'b1),
			.CLKFBIN(fb), .CLKFBOUT(fb), .CLKFBOUTB(),
			.CLKOUT0(clk0), .CLKOUT0B(), .CLKOUT1(clk1), .CLKOUT1B(),
			.CLKOUT2(clk2), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(),
			.CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
			.LOCKED(locked), .CLKINSTOPPED(), .CLKFBSTOPPED(),
			.PWRDWN(1'b0), .RST(rst),
			.DADDR(daddr), .DCLK(dclk), .DEN(den), .DI(di), .DO(dout), .DRDY(drdy), .DWE(dwe),
			.PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE()
		);
	end endgenerate
endmodule
