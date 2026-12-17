// MMCM reconfiguration over the DRP (Xilinx XAPP888 sequence): on `start`, hold the MMCM in
// reset, read-modify-write the MMCM_DRP_STEPS registers of class `cls` from mmcm_drp.vh
// (gen_tables.py; cross-checked against nextpnr's bitstream values by
// sim/hdmi/check_mmcm_drp.py), then release the reset. The caller waits for LOCKED.
// `error` latches if the MMCM never answers (DRDY timeout). MMCM_BW (OPTIMIZED, HIGH, LOW) picks
// the table with that BANDWIDTH's loop filter: it must equal the MMCM's BANDWIDTH attribute.
module mmcm_drp #(
	parameter MMCM_BW = "OPTIMIZED"
) (
	input  wire        clk,         // DCLK
	input  wire        rst,
	input  wire        start,
	input  wire [1:0]  cls,
	output reg         busy,
	output reg         done,        // one-cycle pulse when the writes are complete
	output reg         error,
	output reg         mmcm_rst,
	output reg  [6:0]  daddr,
	output reg  [15:0] di,
	input  wire [15:0] dout,
	output reg         den,
	output reg         dwe,
	input  wire        drdy
);
	`include "mmcm_drp.vh"

	localparam S_IDLE = 0, S_RST = 1, S_RD = 2, S_RDW = 3, S_WR = 4, S_WRW = 5, S_REL = 6;
	reg [2:0]  st;
	reg [1:0]  c;
	reg [3:0]  step;
	reg [7:0]  t;
	wire [5:0]  ri = {c, step};
	wire [38:0] e = MMCM_BW == "LOW"  ? mmcm_drp_rom_low(ri) :
	               MMCM_BW == "HIGH" ? mmcm_drp_rom_high(ri) : mmcm_drp_rom_optimized(ri);
	wire [6:0]  e_addr = e[38:32];
	wire [15:0] e_keep = e[31:16];
	wire [15:0] e_data = e[15:0];

	always @(posedge clk) begin
		den  <= 1'b0;
		dwe  <= 1'b0;
		done <= 1'b0;
		if (rst) begin
			st <= S_IDLE; busy <= 0; mmcm_rst <= 0; error <= 0;
		end else case (st)
		S_IDLE: if (start) begin
			c <= cls; step <= 0; busy <= 1; mmcm_rst <= 1; t <= 0; st <= S_RST;
		end
		S_RST: begin                       // a few cycles of reset before the first access
			t <= t + 8'd1;
			if (t == 8'd7) st <= S_RD;
		end
		S_RD: begin
			daddr <= e_addr; den <= 1'b1; t <= 0; st <= S_RDW;
		end
		S_RDW: begin
			t <= t + 8'd1;
			if (drdy) begin
				di <= (dout & e_keep) | e_data;
				st <= S_WR;
			end else if (t == 8'hff) begin
				error <= 1'b1; st <= S_REL;
			end
		end
		S_WR: begin
			den <= 1'b1; dwe <= 1'b1; t <= 0; st <= S_WRW;
		end
		S_WRW: begin
			t <= t + 8'd1;
			if (drdy) begin
				if (step == MMCM_DRP_STEPS - 1)
					st <= S_REL;
				else begin
					step <= step + 4'd1;
					st <= S_RD;
				end
			end else if (t == 8'hff) begin
				error <= 1'b1; st <= S_REL;
			end
		end
		default: begin                     // S_REL
			mmcm_rst <= 0; busy <= 0; done <= 1; st <= S_IDLE;
		end
		endcase
	end
endmodule
