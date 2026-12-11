// Symbol-level repeater (Phase 3): the deskewed received symbols go to
// the transmitter unchanged, one register stage. Until the receiver is
// locked (or after it loses lock) it sends blanking control tokens with
// no syncs, a defined "no signal" state that keeps the TMDS clock running.
module hdmi_repeater (
	input  wire       clk,
	input  wire       valid,
	input  wire [9:0] s0, s1, s2,
	output reg  [9:0] q0, q1, q2
);
	localparam [9:0] CTRL00 = 10'b1101010100;
	always @(posedge clk) begin
		q0 <= valid ? s0 : CTRL00;
		q1 <= valid ? s1 : CTRL00;
		q2 <= valid ? s2 : CTRL00;
	end
endmodule
