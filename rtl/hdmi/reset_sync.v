// Asynchronous assert, synchronous release after N clocks.
module reset_sync #(parameter integer N = 16) (
	input  wire clk,
	input  wire arst,
	output wire rst
);
	reg [N-1:0] sr = {N{1'b1}};
	always @(posedge clk or posedge arst)
		if (arst)
			sr <= {N{1'b1}};
		else
			sr <= {sr[N-2:0], 1'b0};
	assign rst = sr[N-1];
endmodule
