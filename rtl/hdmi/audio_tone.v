// 1 kHz test tone at 48 kHz from tone_1k.hex. The sample rate is derived
// from the pixel clock with a fractional accumulator: a tick every
// ACC_MOD/ACC_INC clocks (148.5 MHz: 12375/4 = 3093.75 -> exactly 48 kHz).
// `frame` is the IEC 60958 frame number (0..191) of `sample`.
module audio_tone #(
	parameter integer ACC_INC = 4,
	parameter integer ACC_MOD = 12375
) (
	input  wire        clk,
	output reg         tick,
	output reg  [23:0] sample,
	output reg  [7:0]  frame
);
	reg [23:0] rom [0:47];
	initial $readmemh("tone_1k.hex", rom);
	reg [15:0] acc = 0;
	reg [5:0]  idx = 0;
	initial begin
		tick = 0; sample = 0; frame = 0;
	end
	always @(posedge clk) begin
		tick <= 1'b0;
		if (acc + ACC_INC >= ACC_MOD) begin
			acc    <= acc + ACC_INC - ACC_MOD;
			tick   <= 1'b1;
			sample <= rom[idx];
			idx    <= (idx == 47) ? 6'd0 : idx + 6'd1;
			frame  <= (frame == 191) ? 8'd0 : frame + 8'd1;
		end else
			acc <= acc + ACC_INC;
	end
endmodule
