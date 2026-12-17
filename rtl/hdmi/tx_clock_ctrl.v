// TX clean-up PLL supervisor (system clock domain; docs/phases/data/tx-B.md).
//
// The TX clocks come from a second clock stage, a PLLE2_ADV with BANDWIDTH LOW fed by the raw
// TMDS input clock (hdmi_tx_clk.v). Its VCO (800-1600 MHz) needs one of four configurations by
// input frequency (gen_tx_pll.py: P0 160-240 MHz, P1 80-160, P2 40-80, P3 19-40), loaded over the
// DRP like the RX MMCM's (same XAPP888 read-modify-write sequence as mmcm_drp.v).
//
// Sequencing (keeps F2/F3's intent: the TX is reset only when its own clock needs it):
//   S_OFF    PLL in reset, tx_ok 0. When the RX supervisor reports a stable, configured input
//            clock (rx_valid = rx_clock_ctrl.cls_valid) and the measured frequency (tmds_khz)
//            is in a class: reprogram if that class is not loaded, release the reset.
//   S_WAIT   wait for LOCKED (synchronised); no lock in LOCK_MS: reset pulse, retry.
//   S_RUN    tx_ok 1 (the TX serialisers' reset is released in their own clock, hdmi_tx_clk).
//            Leaves only if LOCKED stays low for LOSS_US, or the measured class differs from
//            the loaded one in two consecutive 1 ms samples while rx_valid. RX events (MMCM
//            reset, DRP reprogramming, rx_valid low) do not touch the TX clock: the PLL runs
//            from the input clock, not from the RX MMCM.
//   S_PULSE  1 us PLL reset, then S_OFF.
// A LOCKED glitch shorter than LOSS_US resets nothing (the PLL's dividers keep the x5/x1
// alignment; the elastic buffer tx_cdc absorbs the phase step or re-centres itself).
//
// PRIM = "MMCM" (TX_BUFIO, docs/phases/data/tx-D.md): the clean-up stage is the MMCME2_ADV of bank
// 35's CMT instead (only an MMCM reaches the bank's BUFIO / BUFR). Its VCO is 600-1200 MHz, so it
// uses the RX MMCM's classes and DRP table (gen_tables.py -> mmcm_drp.vh, the MMCM_BW table, incl.
// the power register 0x28): A 120-240 MHz (class 0), B 60-120, C 30-60, D 15-30; CLKOUT0 = 5 x Fin
// in every class. tx_ok is also the BUFR's enable (hdmi_tx_clk: BUFR CLR = ~tx_ok).
module tx_clock_ctrl #(
	parameter         PRIM       = "PLL",  // "PLL" (PLLE2 classes P0-P3) or "MMCM" (MMCM classes A-D)
	parameter         MMCM_BW    = "LOW",  // PRIM = "MMCM": the DRP table's BANDWIDTH (= the MMCM's)
	parameter integer CLK_MHZ    = 125,
	parameter integer LOCK_MS    = 10,
	parameter integer LOSS_US    = 1000,
	parameter integer TICK_US    = 1000,   // class sampling period (1 ms = rx_clock_ctrl's window)
	parameter integer INIT_CLASS = 1
) (
	input  wire        clk,
	input  wire        rst,
	input  wire [31:0] tmds_khz,     // rx_clock_ctrl (sysclk register, updated every 1 ms)
	input  wire        rx_valid,     // rx_clock_ctrl.cls_valid
	input  wire        locked_async, // PLL LOCKED
	output wire        pll_rst,
	output reg  [6:0]  daddr,
	output reg  [15:0] di,
	input  wire [15:0] dout,
	output reg         den,
	output reg         dwe,
	input  wire        drdy,
	output reg         tx_ok,        // PLL configured and locked: TX may run
	output reg  [1:0]  cls,          // class the PLL holds
	output reg         locked,       // synchronised LOCKED
	output reg  [7:0]  relocks,      // reset pulses (lock timeout / loss / class change), saturating
	output reg  [7:0]  reprograms,   // DRP reconfigurations, saturating
	output reg         drp_error
);
	`include "tx_pll_drp.vh"
	`include "mmcm_drp.vh"
	localparam IS_MMCM = PRIM == "MMCM";
	localparam integer STEPS = IS_MMCM ? MMCM_DRP_STEPS : TX_PLL_DRP_STEPS;

	reg [1:0] ls = 2'b00;
	always @(posedge clk) begin
		ls <= {ls[0], locked_async};
		locked <= ls[1];
	end

	// class of a frequency in kHz: {valid, class}
	function [2:0] class_of;
		input [31:0] k;
		if (IS_MMCM) begin
			if      (k > 240000)                 class_of = 3'b000;
			else if (k >= 120000)                class_of = 3'b100;
			else if (k >= 60000)                 class_of = 3'b101;
			else if (k >= 30000)                 class_of = 3'b110;
			else if (k >= 15000)                 class_of = 3'b111;
			else                                 class_of = 3'b000;
		end else begin
			if      (k > 250000)                 class_of = 3'b000;
			else if (k >= 160000)                class_of = 3'b100;
			else if (k >= 80000)                 class_of = 3'b101;
			else if (k >= 40000)                 class_of = 3'b110;
			else if (k >= 19000)                 class_of = 3'b111;
			else                                 class_of = 3'b000;
		end
	endfunction
	reg [2:0] kcls = 3'b000;      // registered: the compare chain stays off the FSM's paths
	always @(posedge clk) kcls <= class_of(tmds_khz);

	// class sampling tick (TICK_US)
	localparam integer MS = TICK_US * CLK_MHZ;
	reg [17:0] mcnt = 0;
	reg        ms = 1'b0;
	always @(posedge clk) begin
		ms   <= (mcnt == MS - 1);
		mcnt <= (mcnt == MS - 1) ? 18'd0 : mcnt + 18'd1;
	end

	// ---- DRP read-modify-write engine (mmcm_drp.v's sequence, PLL or MMCM table)
	reg        drp_start = 1'b0, drp_busy = 1'b0, drp_done = 1'b0, drp_rst = 1'b0;
	reg [1:0]  drp_cls = INIT_CLASS;
	reg [2:0]  dst;
	reg [3:0]  step;
	reg [7:0]  dt;
	wire [5:0]  ri = {drp_cls, step};
	wire [38:0] e = !IS_MMCM          ? tx_pll_drp_rom(ri) :
	                MMCM_BW == "LOW"  ? mmcm_drp_rom_low(ri) :
	                MMCM_BW == "HIGH" ? mmcm_drp_rom_high(ri) : mmcm_drp_rom_optimized(ri);
	localparam D_IDLE = 0, D_RST = 1, D_RD = 2, D_RDW = 3, D_WR = 4, D_WRW = 5, D_REL = 6;
	always @(posedge clk) begin
		den  <= 1'b0;
		dwe  <= 1'b0;
		drp_done <= 1'b0;
		if (rst) begin
			dst <= D_IDLE; drp_busy <= 0; drp_rst <= 0; drp_error <= 0;
		end else case (dst)
		D_IDLE: if (drp_start) begin
			step <= 0; drp_busy <= 1; drp_rst <= 1; dt <= 0; dst <= D_RST;
		end
		D_RST: begin
			dt <= dt + 8'd1;
			if (dt == 8'd7) dst <= D_RD;
		end
		D_RD: begin
			daddr <= e[38:32]; den <= 1'b1; dt <= 0; dst <= D_RDW;
		end
		D_RDW: begin
			dt <= dt + 8'd1;
			if (drdy) begin
				di <= (dout & e[31:16]) | e[15:0];
				dst <= D_WR;
			end else if (dt == 8'hff) begin
				drp_error <= 1'b1; dst <= D_REL;
			end
		end
		D_WR: begin
			den <= 1'b1; dwe <= 1'b1; dt <= 0; dst <= D_WRW;
		end
		D_WRW: begin
			dt <= dt + 8'd1;
			if (drdy) begin
				if (step == STEPS - 1)
					dst <= D_REL;
				else begin
					step <= step + 4'd1;
					dst <= D_RD;
				end
			end else if (dt == 8'hff) begin
				drp_error <= 1'b1; dst <= D_REL;
			end
		end
		default: begin
			drp_rst <= 0; drp_busy <= 0; drp_done <= 1; dst <= D_IDLE;
		end
		endcase
	end

	// ---- supervisor
	localparam S_OFF = 0, S_PROG = 1, S_WAIT = 2, S_RUN = 3, S_PULSE = 4;
	reg [2:0]  st;
	reg        hold_rst;
	reg [31:0] t;
	reg [1:0]  mcls;          // class the PLL registers hold
	reg        miss;          // the last 1 ms sample disagreed with mcls
	assign pll_rst = hold_rst | drp_rst;

	always @(posedge clk) begin
		drp_start <= 1'b0;
		if (rst) begin
			st <= S_OFF; hold_rst <= 1'b1; tx_ok <= 1'b0; mcls <= INIT_CLASS; cls <= INIT_CLASS;
			relocks <= 0; reprograms <= 0; t <= 0; miss <= 1'b0;
		end else begin
			t <= t + 1;
			case (st)
			S_OFF: begin
				hold_rst <= 1'b1;
				tx_ok    <= 1'b0;
				miss     <= 1'b0;
				if (ms && rx_valid && kcls[2]) begin
					if (kcls[1:0] != mcls) begin
						drp_cls <= kcls[1:0]; drp_start <= 1'b1; st <= S_PROG;
						if (reprograms != 8'hff) reprograms <= reprograms + 8'd1;
					end else begin
						hold_rst <= 1'b0; t <= 0; st <= S_WAIT;
					end
				end
			end
			S_PROG: if (drp_done) begin
				mcls <= drp_cls; hold_rst <= 1'b0; t <= 0; st <= S_WAIT;
			end
			S_WAIT: begin
				cls <= mcls;
				if (locked) begin
					tx_ok <= 1'b1; t <= 0; st <= S_RUN;
				end else if (t == LOCK_MS * 1000 * CLK_MHZ) begin
					if (relocks != 8'hff) relocks <= relocks + 8'd1;
					t <= 0; st <= S_PULSE;
				end
			end
			S_RUN: begin
				if (locked)
					t <= 0;
				if (ms)
					miss <= rx_valid && kcls[2] && kcls[1:0] != mcls;
				if ((ms && miss && rx_valid && kcls[2] && kcls[1:0] != mcls) ||
				    (!locked && t == LOSS_US * CLK_MHZ)) begin
					if (relocks != 8'hff) relocks <= relocks + 8'd1;
					tx_ok <= 1'b0; t <= 0; st <= S_PULSE;
				end
			end
			default: begin                                 // S_PULSE
				hold_rst <= 1'b1;
				tx_ok    <= 1'b0;
				if (t == CLK_MHZ)
					st <= S_OFF;
			end
			endcase
		end
	end
endmodule
