// Feasibility test (tx-D): CMT output in bank 35's region -> BUFIO (x5) + BUFR /5 (x1) -> OSERDES.
// USE_PLL = 0: MMCME2_ADV_X1Y2; 1: PLLE2_ADV_X1Y2 (expected unroutable: no PERF path from the PLL).
module tbio_top #(parameter integer USE_PLL = 0, parameter integer X1_BUFG = 0) (
	input  wire sysclk,
	output wire hdmi_out_clk_p, hdmi_out_clk_n,
	output wire [2:0] hdmi_out_data_p, hdmi_out_data_n
);
	wire fb, x5_u, x1_u, locked, x5, x1;
	generate if (USE_PLL) begin : p
		(* LOC = "PLLE2_ADV_X1Y2" *)
		PLLE2_ADV #(.BANDWIDTH("LOW"), .CLKIN1_PERIOD(8.0), .DIVCLK_DIVIDE(1), .CLKFBOUT_MULT(12),
			.CLKOUT0_DIVIDE(2), .CLKOUT1_DIVIDE(10)) pll (.CLKIN1(sysclk), .CLKIN2(1'b0), .CLKINSEL(1'b1), .CLKFBIN(fb),
			.CLKFBOUT(fb), .CLKOUT0(x5_u), .CLKOUT1(x1_u), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0),
			.DADDR(7'd0), .DCLK(1'b0), .DEN(1'b0), .DI(16'd0), .DWE(1'b0));
	end else begin : m
		(* LOC = "MMCME2_ADV_X1Y2" *)
		MMCME2_ADV #(.BANDWIDTH("LOW"), .CLKIN1_PERIOD(8.0), .DIVCLK_DIVIDE(1), .CLKFBOUT_MULT_F(5.94),
			.CLKOUT0_DIVIDE_F(1.0), .CLKOUT1_DIVIDE(5)) mmcm (.CLKIN1(sysclk), .CLKIN2(1'b0), .CLKINSEL(1'b1), .CLKFBIN(fb),
			.CLKFBOUT(fb), .CLKOUT0(x5_u), .CLKOUT1(x1_u), .LOCKED(locked), .PWRDWN(1'b0), .RST(1'b0),
			.DADDR(7'd0), .DCLK(1'b0), .DEN(1'b0), .DI(16'd0), .DWE(1'b0),
			.PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0));
	end endgenerate
	BUFIO bio (.I(x5_u), .O(x5));
	generate if (X1_BUFG) begin : g1
		BUFG bg (.I(x1_u), .O(x1));
	end else begin : r1
		BUFR #(.BUFR_DIVIDE("5"), .SIM_DEVICE("7SERIES")) br (.I(x5_u), .CE(1'b1), .CLR(~locked), .O(x1));
	end endgenerate
	reg [3:0] rs = 4'hf;
	always @(posedge x1 or negedge locked) if (!locked) rs <= 4'hf; else rs <= {rs[2:0], 1'b0};
	reg [9:0] cnt = 0;
	always @(posedge x1) cnt <= cnt + 1'b1;
	wire [3:0] s;
	xil_oserdes10 l0 (.clk_x5(x5), .clk_x1(x1), .rst(rs[3]), .d(cnt), .q(s[0]));
	xil_oserdes10 l1 (.clk_x5(x5), .clk_x1(x1), .rst(rs[3]), .d(~cnt), .q(s[1]));
	xil_oserdes10 l2 (.clk_x5(x5), .clk_x1(x1), .rst(rs[3]), .d({cnt[4:0], cnt[9:5]}), .q(s[2]));
	xil_oserdes10 lc (.clk_x5(x5), .clk_x1(x1), .rst(rs[3]), .d(10'b0000011111), .q(s[3]));
	OBUFDS b0 (.I(s[0]), .O(hdmi_out_data_p[0]), .OB(hdmi_out_data_n[0]));
	OBUFDS b1 (.I(s[1]), .O(hdmi_out_data_p[1]), .OB(hdmi_out_data_n[1]));
	OBUFDS b2 (.I(s[2]), .O(hdmi_out_data_p[2]), .OB(hdmi_out_data_n[2]));
	OBUFDS bc (.I(s[3]), .O(hdmi_out_clk_p), .OB(hdmi_out_clk_n));
endmodule
