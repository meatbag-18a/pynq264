// Phase 4 hardware check (D3): consumer of the audio FIFO's read stream in
// the system clock domain. Idle: drains the stream and discards it (unless
// `hold` is set, which stops draining so the FIFO fills and overflows: an
// overflow test). `arm` starts a capture of 2^CAP_AW consecutive stream
// words into a RAM, starting at the next block header (or at once, `imm`);
// the RAM is read through a second port in another clock domain (TCK, by
// aud_jtag) once `state` is DONE. Stream words are stored unchanged, so the
// capture checks the decoder, the FIFO, its block headers and PTS together.
module aud_capture #(
	parameter integer CAP_AW = 14        // 16384 x 64 bit = 32 RAMB36
) (
	input  wire              clk,
	input  wire              arm,
	input  wire              imm,
	input  wire              hold_on,
	input  wire              hold_off,
	input  wire              clr,
	input  wire              s_valid,
	input  wire [63:0]       s_data,
	output wire              s_ready,
	output reg  [1:0]        state,      // 0 idle, 1 waiting for a header, 2 filling, 3 done
	output reg  [CAP_AW:0]   count,      // words stored
	output reg               hold,
	output reg  [31:0]       drained,    // stream words taken (wraps)
	// capture RAM read port
	input  wire              rclk,
	input  wire [CAP_AW-1:0] raddr,
	output reg  [63:0]       rdata       // one rclk after raddr
);
	localparam [1:0] IDLE = 2'd0, WAIT = 2'd1, FILL = 2'd2, DONE = 2'd3;
	localparam integer DEPTH = 1 << CAP_AW;
	localparam integer NB    = 8;              // RAM banks, 4 RAMB36 each at CAP_AW = 14
	localparam integer BAW   = CAP_AW - 3;

	initial begin
		state = IDLE; count = 0; hold = 1'b0; drained = 0;
	end
	assign s_ready = (state == WAIT || state == FILL) ? 1'b1 : !hold;
	wire take = s_valid && s_ready;

	// two register stages in front of the RAM: the second is one copy per bank
	// (the RAMB36 are spread over the die; one register driving all of them
	// does not meet 125 MHz)
	reg              we = 1'b0;
	reg [CAP_AW-1:0] wa;
	reg [63:0]       wd;
	always @(posedge clk) begin
		we <= 1'b0;
		if (take)
			drained <= drained + 32'd1;
		if (hold_on)  hold <= 1'b1;
		if (hold_off) hold <= 1'b0;
		if (clr)      drained <= 0;
		case (state)
		WAIT: if (take && s_data[63]) begin
			we <= 1'b1; wa <= 0; wd <= s_data;
			count <= 1; state <= FILL;
		end
		FILL: if (take) begin
			we <= 1'b1; wa <= count[CAP_AW-1:0]; wd <= s_data;
			count <= count + 1'b1;
			if (count == DEPTH - 1)
				state <= DONE;
		end
		default: ;
		endcase
		if (arm) begin
			state <= imm ? FILL : WAIT;
			count <= 0;
		end
	end
	wire [63:0] bq [0:NB-1];
	reg  [2:0]  rsel;
	genvar b;
	generate for (b = 0; b < NB; b = b + 1) begin : bank
		reg [63:0]    m [0:(1 << BAW)-1];
		reg           bwe = 1'b0;
		reg [BAW-1:0] ba;
		reg [63:0]    bd;
		reg [63:0]    q;
		always @(posedge clk) begin
			bwe <= we && wa[CAP_AW-1:BAW] == b;
			if (wa[CAP_AW-1:BAW] == b) begin      // per-bank enable: copies stay distinct
				ba <= wa[BAW-1:0];
				bd <= wd;
			end
			if (bwe)
				m[ba] <= bd;
		end
		always @(posedge rclk)
			q <= m[raddr[BAW-1:0]];
		assign bq[b] = q;
	end endgenerate
	always @(posedge rclk)
		rsel <= raddr[CAP_AW-1:BAW];
	always @(*)
		rdata = bq[rsel];
endmodule
