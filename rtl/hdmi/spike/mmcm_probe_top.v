// Probe design for sim/hdmi/check_mmcm_drp.py: four MMCMs statically configured as the RX
// clock classes A (MULT 5, /1, /5), B (MULT 10, /2, /10), C (MULT 20, /4, /20) and
// D (MULT 40, /8, /40) at BANDWIDTH MMCM_BW (build.sh PARAMS='MMCM_BW="LOW"'), so the
// bitstream writer's values for every class and bandwidth can be compared with the DRP
// table. Not a functional design (all four run from sysclk; CLKIN_PERIOD as the RX classes).
module mmcm_probe_top #(
	parameter MMCM_BW = "OPTIMIZED"
) (input wire sysclk, output wire [3:0] led);
	wire [7:0] o;
	wire [3:0] l;
	genvar i;
	generate for (i = 0; i < 4; i = i + 1) begin : m
		localparam integer M = 5 << i;
		xil_mmcm #(.CLKIN_PERIOD(6.734 * (1 << i)), .DIVCLK(1), .MULT_F(M), .DIV0_F(1 << i), .DIV1(M),
		           .DIV2(5), .BANDWIDTH(MMCM_BW))
			mm (.clkin(sysclk), .rst(1'b0), .clk0(o[2 * i]), .clk1(o[2 * i + 1]), .clk2(), .locked(l[i]),
			    .dclk(1'b0), .den(1'b0), .dwe(1'b0), .daddr(7'd0), .di(16'd0), .dout(), .drdy());
	end endgenerate
	reg [7:0] r;
	generate for (i = 0; i < 8; i = i + 1) begin : g
		wire b;
		xil_bufg bg (.i(o[i]), .o(b));
		always @(posedge b) r[i] <= ~r[i];
	end endgenerate
	assign led = r[3:0] ^ r[7:4] ^ l;
endmodule
