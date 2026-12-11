// Probe design for sim/hdmi/check_mmcm_drp.py: two MMCMs statically configured as the RX
// clock classes C (MULT 20, /4, /20) and D (MULT 40, /8, /40), so the bitstream writer's
// values for those classes can be compared with the DRP table. Not a functional design.
module mmcm_probe_top (input wire sysclk, output wire [3:0] led);
	wire [3:0] o;
	wire l0, l1;
	xil_mmcm #(.CLKIN_PERIOD(22.222), .DIVCLK(1), .MULT_F(20.0), .DIV0_F(4.0), .DIV1(20), .DIV2(5))
		c (.clkin(sysclk), .rst(1'b0), .clk0(o[0]), .clk1(o[1]), .clk2(), .locked(l0),
		   .dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	xil_mmcm #(.CLKIN_PERIOD(44.444), .DIVCLK(1), .MULT_F(40.0), .DIV0_F(8.0), .DIV1(40), .DIV2(5))
		d (.clkin(sysclk), .rst(1'b0), .clk0(o[2]), .clk1(o[3]), .clk2(), .locked(l1),
		   .dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	reg [3:0] r;
	genvar i;
	generate for (i = 0; i < 4; i = i + 1) begin : g
		wire b;
		xil_bufg bg (.i(o[i]), .o(b));
		always @(posedge b) r[i] <= ~r[i];
	end endgenerate
	assign led = r ^ {l0, l1, l0, l1};
endmodule
