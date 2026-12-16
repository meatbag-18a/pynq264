// PLLE2_ADV with internal feedback, two outputs (unbuffered; put each through xil_bufg) and the
// DRP port. Fvco = Fin * MULT / DIVCLK must be 800..1600 MHz on a -1 part, Fin >= 19 MHz.
// rst is asynchronous and must be pulsed after CLKIN returns. LOC_X1Y2 = 1 pins the PLL to
// PLLE2_ADV_X1Y2, the CMT of bank 35's clock region (HDMI OUT; the sysclk MMCM takes that CMT's
// MMCM), through the cell's LOC attribute (nextpnr's preplace_clocking).
module xil_pll #(
	parameter real    CLKIN_PERIOD = 6.734,
	parameter integer DIVCLK       = 1,
	parameter integer MULT         = 10,
	parameter integer DIV0         = 2,
	parameter integer DIV1         = 10,
	parameter         BANDWIDTH    = "LOW",
	parameter integer LOC_X1Y2     = 1
) (
	input  wire        clkin,
	input  wire        rst,
	output wire        clk0,
	output wire        clk1,
	output wire        locked,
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
		(* LOC = "PLLE2_ADV_X1Y2" *)
		PLLE2_ADV #(
			.BANDWIDTH(BANDWIDTH), .COMPENSATION("INTERNAL"),
			.CLKIN1_PERIOD(CLKIN_PERIOD), .DIVCLK_DIVIDE(DIVCLK),
			.CLKFBOUT_MULT(MULT), .CLKFBOUT_PHASE(0.0),
			.CLKOUT0_DIVIDE(DIV0), .CLKOUT0_PHASE(0.0), .CLKOUT0_DUTY_CYCLE(0.5),
			.CLKOUT1_DIVIDE(DIV1), .CLKOUT1_PHASE(0.0), .CLKOUT1_DUTY_CYCLE(0.5),
			.STARTUP_WAIT("FALSE")
		) pll (
			.CLKIN1(clkin), .CLKIN2(1'b0), .CLKINSEL(1'b1),
			.CLKFBIN(fb), .CLKFBOUT(fb),
			.CLKOUT0(clk0), .CLKOUT1(clk1), .CLKOUT2(), .CLKOUT3(), .CLKOUT4(), .CLKOUT5(),
			.LOCKED(locked), .PWRDWN(1'b0), .RST(rst),
			.DADDR(daddr), .DCLK(dclk), .DEN(den), .DI(di), .DO(dout), .DRDY(drdy), .DWE(dwe)
		);
	end else begin : noloc
		PLLE2_ADV #(
			.BANDWIDTH(BANDWIDTH), .COMPENSATION("INTERNAL"),
			.CLKIN1_PERIOD(CLKIN_PERIOD), .DIVCLK_DIVIDE(DIVCLK),
			.CLKFBOUT_MULT(MULT), .CLKFBOUT_PHASE(0.0),
			.CLKOUT0_DIVIDE(DIV0), .CLKOUT0_PHASE(0.0), .CLKOUT0_DUTY_CYCLE(0.5),
			.CLKOUT1_DIVIDE(DIV1), .CLKOUT1_PHASE(0.0), .CLKOUT1_DUTY_CYCLE(0.5),
			.STARTUP_WAIT("FALSE")
		) pll (
			.CLKIN1(clkin), .CLKIN2(1'b0), .CLKINSEL(1'b1),
			.CLKFBIN(fb), .CLKFBOUT(fb),
			.CLKOUT0(clk0), .CLKOUT1(clk1), .CLKOUT2(), .CLKOUT3(), .CLKOUT4(), .CLKOUT5(),
			.LOCKED(locked), .PWRDWN(1'b0), .RST(rst),
			.DADDR(daddr), .DCLK(dclk), .DEN(den), .DI(di), .DO(dout), .DRDY(drdy), .DWE(dwe)
		);
	end endgenerate
endmodule
