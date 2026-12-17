module OSERDESE2 #(
	parameter DATA_RATE_OQ = "DDR", parameter DATA_RATE_TQ = "SDR", parameter integer DATA_WIDTH = 10,
	parameter SERDES_MODE = "MASTER", parameter integer TRISTATE_WIDTH = 1,
	parameter TBYTE_CTL = "FALSE", parameter TBYTE_SRC = "FALSE",
	parameter [0:0] INIT_OQ = 1'b0, parameter [0:0] SRVAL_OQ = 1'b0
) (
	output reg OQ, output OFB, output TQ, output TFB, output SHIFTOUT1, output SHIFTOUT2, output TBYTEOUT,
	input CLK, input CLKDIV, input D1, D2, D3, D4, D5, D6, D7, D8,
	input TCE, OCE, TBYTEIN, RST, SHIFTIN1, SHIFTIN2, T1, T2, T3, T4
);
	reg [9:0] word = 0, sr = 0;
	reg [3:0] edge_n = 0;
	assign SHIFTOUT1 = D3;   // slave: its D3/D4, sampled by the master on CLKDIV
	assign SHIFTOUT2 = D4;
	assign OFB = OQ; assign TQ = 1'b0; assign TFB = 1'b0; assign TBYTEOUT = 1'b0;
	initial OQ = 0;
	always @(posedge CLKDIV) begin
		word <= {SHIFTIN2, SHIFTIN1, D8, D7, D6, D5, D4, D3, D2, D1};
	end
	// ten CLK edges per CLKDIV period; edge 0 coincides with CLKDIV rising
	always @(posedge CLKDIV) edge_n <= 0;
	always @(CLK) begin
		if (RST) begin
			OQ <= 1'b0;
			sr <= 10'd0;     // the reset clears the shifter too (no stale bits after release)
		end else begin
			#1;
			if (edge_n == 2) begin
				OQ <= word[0];
				sr <= word >> 1;
			end else begin
				OQ <= sr[0];
				sr <= sr >> 1;
			end
			edge_n <= (edge_n == 9) ? 4'd0 : edge_n + 4'd1;
		end
	end
endmodule
