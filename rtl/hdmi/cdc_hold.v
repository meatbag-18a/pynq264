// Quasi-static multi-bit value from clock domain A to B (e.g. the RX clock
// supervisor's TMDS kHz, sysclk -> recovered pixel clock). Every 2^PER_LOG2
// A clocks, A copies `d` into a hold register and flips a toggle; B copies
// the hold register two to three B clocks after it sees the toggle change.
// The hold register is then stable for 2^PER_LOG2 A clocks, so this is safe
// while 4 B periods < 2^PER_LOG2 A periods (16: 524 us at 125 MHz). If B's
// clock stops, `q` keeps the last value.
module cdc_hold #(
	parameter integer W = 20,
	parameter integer PER_LOG2 = 16
) (
	input  wire         aclk,
	input  wire [W-1:0] d,
	input  wire         bclk,
	output reg  [W-1:0] q
);
	reg [W-1:0]        hold = 0;
	reg                tog = 1'b0;
	reg [PER_LOG2-1:0] cnt = 0;
	always @(posedge aclk) begin
		cnt <= cnt + 1'b1;
		if (cnt == 0) begin
			hold <= d;
			tog  <= ~tog;
		end
	end
	(* ASYNC_REG = "TRUE" *) reg [2:0] ts = 3'd0;
	initial q = 0;
	always @(posedge bclk) begin
		ts <= {ts[1:0], tog};
		if (ts[2] ^ ts[1])
			q <= hold;
	end
endmodule
