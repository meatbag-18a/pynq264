// Serialises one HDMI data-island packet (HDMI 1.4 §5.2.3) over 32 pixel
// clocks, adding the BCH parity on the fly: header 24 bits + 8 parity on
// channel 0 bit 2; four subpackets of 56 bits + 8 parity, two bits per
// clock, on channels 1 and 2. `load` latches a new packet (pixel 0 is
// output in the clock after load); `step` advances one pixel.
// Outputs are combinational from registers.
module hdmi_packet (
	input  wire         clk,
	input  wire         load,
	input  wire         step,
	input  wire [23:0]  hdr,     // {HB2, HB1, HB0}
	input  wire [223:0] sub,     // subpacket i = sub[56*i +: 56] = {SB6..SB0}
	output wire         hbit,    // channel 0 bit 2
	output wire         first,   // pixel 0 of the packet (channel 0 bit 3 = ~first)
	output wire [3:0]   ch1,     // {sp3, sp2, sp1, sp0} even bits
	output wire [3:0]   ch2      // odd bits
);
	function [7:0] ecc1;   // one bit through the reflected BCH register
		input [7:0] e;
		input b;
		ecc1 = (e >> 1) ^ ((e[0] ^ b) ? 8'b10000011 : 8'd0);
	endfunction

	reg [4:0]  k = 0;
	reg [23:0] hsr;
	reg [7:0]  hecc;
	reg [55:0] ssr [0:3];
	reg [7:0]  secc [0:3];

	assign first = (k == 0);
	assign hbit  = (k < 24) ? hsr[0] : hecc[0];
	genvar i;
	generate for (i = 0; i < 4; i = i + 1) begin : sp
		assign ch1[i] = (k < 28) ? ssr[i][0] : secc[i][0];
		assign ch2[i] = (k < 28) ? ssr[i][1] : secc[i][1];
		always @(posedge clk) begin
			if (load) begin
				ssr[i]  <= sub[56*i +: 56];
				secc[i] <= 8'd0;
			end else if (step) begin
				if (k < 28) begin
					ssr[i]  <= ssr[i] >> 2;
					secc[i] <= ecc1(ecc1(secc[i], ssr[i][0]), ssr[i][1]);
				end else
					secc[i] <= secc[i] >> 2;
			end
		end
	end endgenerate

	always @(posedge clk) begin
		if (load) begin
			k    <= 0;
			hsr  <= hdr;
			hecc <= 8'd0;
		end else if (step) begin
			k <= k + 5'd1;
			if (k < 24) begin
				hsr  <= hsr >> 1;
				hecc <= ecc1(hecc, hsr[0]);
			end else
				hecc <= hecc >> 1;
		end
	end
endmodule
