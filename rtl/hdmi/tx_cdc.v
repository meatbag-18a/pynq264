// Elastic buffer for the repeater's symbols: recovered pixel clock (wclk = rx1) -> TX pixel clock
// (rclk = tx1 from the clean-up PLL). Both clocks come from the same TMDS input clock, so they have
// the same frequency and a fixed but unknown phase (plus the jitter the PLL filters out).
//
// 16-entry LUT RAM, written every wclk cycle (no flow control). The write pointer crosses as a
// Gray code through two flops (one bit changes per wclk cycle, so a sample is either the old or
// the new value). The read side:
//   ALIGN  sends the blanking control token (CTRL00, as hdmi_repeater does while not valid) and
//          sets the read pointer TARGET entries behind the synchronised write pointer;
//          after QUAL cycles in which the distance stays in [LO, HI] it goes to RUN.
//   RUN    the read pointer runs free (one entry per rclk): the latency is fixed from here on
//          and the output is the input symbol for symbol. The distance is only watched: if it
//          leaves [LO, HI] (write side stopped or reset, a phase step of more than 3 cycles),
//          or the write side is in reset, back to ALIGN (slips counts these).
// Distance d = synchronised write pointer - read pointer. The synchronised pointer lags the true
// one by 1-2 rclk cycles, so the true distance is d + 1..2: d >= 1 reads an entry written at
// least one full cycle before; d <= 13 never reads a slot the writer is overwriting (16 entries).
// The window is checked from a register, so RUN ends one read after d leaves it: LO 3 keeps that
// read at d >= 2 when the write side stops (pointer frozen), HI 11 keeps it at d <= 12.
// TARGET 7, window [3, 11]: +-4 cycles of phase wander before a re-centre.
// Latency in RUN: about TARGET + 3 + 1 (output register) = 11 pixel clocks after the repeater.
module tx_cdc #(
	parameter integer W      = 30,
	parameter [3:0]   TARGET = 4'd7,
	parameter [3:0]   LO     = 4'd3,
	parameter [3:0]   HI     = 4'd11,
	parameter integer QUAL   = 16,
	parameter [W-1:0] BLANK  = {3{10'b1101010100}}
) (
	input  wire         wclk,
	input  wire         wrst,      // wclk domain (asynchronous assert): write side stopped
	input  wire [W-1:0] d,
	input  wire         rclk,
	input  wire         rrst,      // rclk domain (asynchronous assert, synchronous release)
	output reg  [W-1:0] q,
	output reg          run,       // rclk: passing symbols
	output reg  [7:0]   slips      // rclk: RUN -> ALIGN events (saturating)
);
	// ---- write side
	reg [W-1:0] mem [0:15];
	reg [3:0]   wbin = 4'd0;
	reg [3:0]   wgray = 4'd0;
	wire [3:0]  wnext = wbin + 4'd1;
	always @(posedge wclk) begin
		mem[wbin] <= d;
	end
	always @(posedge wclk or posedge wrst)
		if (wrst) begin
			wbin  <= 4'd0;
			wgray <= 4'd0;
		end else begin
			wbin  <= wnext;
			wgray <= wnext ^ (wnext >> 1);
		end

	// ---- read side
	(* ASYNC_REG = "TRUE" *) reg [3:0] wg1 = 4'd0;
	(* ASYNC_REG = "TRUE" *) reg [3:0] wg2 = 4'd0;
	(* ASYNC_REG = "TRUE" *) reg [1:0] wr_s = 2'b00;    // write side running (not in reset)
	always @(posedge rclk) begin
		wg1  <= wgray;
		wg2  <= wg1;
	end
	always @(posedge rclk or posedge wrst)
		if (wrst) wr_s <= 2'b00;
		else      wr_s <= {wr_s[0], 1'b1};
	wire [3:0] wb = {wg2[3], wg2[3] ^ wg2[2], wg2[3] ^ wg2[2] ^ wg2[1], wg2[3] ^ wg2[2] ^ wg2[1] ^ wg2[0]};
	reg  [3:0] rbin = 4'd0;
	wire [3:0] wdist = wb - rbin;
	reg        in_win = 1'b0;
	reg  [4:0] qcnt = 5'd0;
	wire [W-1:0] rd = mem[rbin];
	always @(posedge rclk) begin
		in_win <= (wdist >= LO) && (wdist <= HI) && wr_s[1];
		if (rrst) begin
			run   <= 1'b0;
			slips <= 8'd0;
			qcnt  <= 5'd0;
			rbin  <= 4'd0;
			q     <= BLANK;
		end else begin
			q <= run ? rd : BLANK;
			if (run) begin
				rbin <= rbin + 4'd1;
				if (!in_win) begin
					run  <= 1'b0;
					qcnt <= 5'd0;
					if (slips != 8'hff) slips <= slips + 8'd1;
				end
			end else if (qcnt == 5'd0) begin
				// (re)centre: TARGET behind the write pointer, one entry ahead for this clock
				rbin <= wb - TARGET + 4'd1;
				qcnt <= 5'd1;
			end else begin
				rbin <= rbin + 4'd1;
				// in_win lags wdist by one clock: skip the first sample after a (re)centre
				if (!in_win && qcnt != 5'd1)
					qcnt <= 5'd0;
				else if (qcnt == QUAL[4:0])
					run <= 1'b1;
				else
					qcnt <= qcnt + 5'd1;
			end
		end
	end
endmodule
