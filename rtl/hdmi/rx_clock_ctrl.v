// RX clock supervisor (system clock domain). Measures the raw TMDS clock (a /16 toggle from
// hdmi_rx_phy) over WIN_US microseconds, picks the MMCM class for that frequency and keeps the
// recovered-clock MMCM configured, reset and locked:
//   class 0: 120-240 MHz   1: 60-120   2: 30-60   3: 15-30   (VCO 600-1200 MHz in each)
// - no or out-of-range clock: MMCM held in reset
// - a class seen in two consecutive windows that differs from the MMCM's present one:
//   reprogram over the DRP (mmcm_drp), then wait for LOCKED
// - no lock within LOCK_MS, or lock lost for more than 1 ms: reset pulse and retry
// The bitstream's static MMCM configuration is INIT_CLASS.
module rx_clock_ctrl #(
	parameter integer CLK_MHZ    = 125,
	parameter integer WIN_US     = 1000,
	parameter integer LOCK_MS    = 10,
	parameter integer INIT_CLASS = 0,
	parameter         MMCM_BW    = "OPTIMIZED"    // MMCM BANDWIDTH: picks the DRP table's loop filter
) (
	input  wire        clk,
	input  wire        rst,
	input  wire        tclk_tog,      // asynchronous: raw TMDS clock / 16
	input  wire        locked_async,  // MMCM LOCKED
	output wire        mmcm_rst,
	// DRP to the MMCM
	output wire [6:0]  daddr,
	output wire [15:0] di,
	input  wire [15:0] dout,
	output wire        den,
	output wire        dwe,
	input  wire        drdy,
	// status
	output reg  [31:0] tmds_khz,      // raw TMDS clock frequency
	output reg  [1:0]  cls,           // class the MMCM is configured for
	output reg         cls_valid,     // a valid clock is present and the MMCM is configured for it
	output reg         locked,        // synchronised LOCKED
	output reg  [7:0]  reprograms,    // DRP reconfigurations (saturating)
	output reg  [7:0]  relocks,       // reset pulses for lock loss / lock timeout (saturating)
	output wire        drp_error
);
	localparam integer WIN = WIN_US * CLK_MHZ;
	// toggle edges per window at F MHz: F * WIN_US / 8
	localparam integer E15 = 15 * WIN_US / 8, E30 = 30 * WIN_US / 8, E60 = 60 * WIN_US / 8,
	                   E120 = 120 * WIN_US / 8, E240 = 240 * WIN_US / 8;

	// ---- frequency measurement
	reg [2:0] ts = 0;
	reg [1:0] ls = 0;
	always @(posedge clk) begin
		ts <= {ts[1:0], tclk_tog};
		ls <= {ls[0], locked_async};
		locked <= ls[1];
	end
	reg [31:0] wcnt = 0;
	reg [23:0] edges = 0, e_last = 0;
	reg        tick = 0;
	always @(posedge clk) begin
		tick <= 1'b0;
		if (wcnt == WIN - 1) begin
			wcnt     <= 0;
			e_last   <= edges;
			tmds_khz <= edges * (8000 / WIN_US);
			edges    <= (ts[2] != ts[1]) ? 24'd1 : 24'd0;
			tick     <= 1'b1;
		end else begin
			wcnt <= wcnt + 1;
			if (ts[2] != ts[1])
				edges <= edges + 24'd1;
		end
	end

	// class of the last window (no hysteresis: that would take the VCO outside 600-1200 MHz;
	// two consecutive identical windows are required instead, and no common video clock lies
	// within the 8 kHz measurement step of a boundary)
	function [2:0] class_of;    // {valid, class}
		input [23:0] e;
		begin
			if      (e >= E120 && e <= E240) class_of = 3'b100;
			else if (e >= E60  && e <  E120) class_of = 3'b101;
			else if (e >= E30  && e <  E60)  class_of = 3'b110;
			else if (e >= E15  && e <  E30)  class_of = 3'b111;
			else class_of = 3'b000;
		end
	endfunction

	// ---- supervisor
	reg  [2:0] seen;
	reg        stable;
	reg        drp_start;
	reg  [1:0] drp_cls;
	wire       drp_busy, drp_done, drp_rst;
	mmcm_drp #(.MMCM_BW(MMCM_BW)) drp (.clk(clk), .rst(rst), .start(drp_start), .cls(drp_cls), .busy(drp_busy),
		.done(drp_done), .error(drp_error), .mmcm_rst(drp_rst),
		.daddr(daddr), .di(di), .dout(dout), .den(den), .dwe(dwe), .drdy(drdy));

	localparam S_NOCLK = 0, S_PROG = 1, S_WAIT = 2, S_LOCKED = 3, S_PULSE = 4;
	reg [2:0]  st;
	reg        hold_rst;
	reg [31:0] t;
	reg [1:0]  mcls;       // class the MMCM registers hold
	assign mmcm_rst = hold_rst | drp_rst;

	always @(posedge clk) begin
		drp_start <= 1'b0;
		if (rst) begin
			st <= S_NOCLK; hold_rst <= 1'b1; mcls <= INIT_CLASS; cls <= INIT_CLASS; cls_valid <= 0;
			reprograms <= 0; relocks <= 0; seen <= 0; stable <= 0; t <= 0;
		end else begin
			if (tick) begin
				seen   <= class_of(e_last);
				stable <= (class_of(e_last) == seen);
			end
			t <= t + 1;
			case (st)
			S_NOCLK: begin
				hold_rst  <= 1'b1;
				cls_valid <= 1'b0;
				if (tick && stable && seen[2]) begin
					if (seen[1:0] != mcls) begin
						drp_cls <= seen[1:0]; drp_start <= 1'b1; st <= S_PROG;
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
					cls_valid <= 1'b1; st <= S_LOCKED;
				end else if (t == LOCK_MS * 1000 * CLK_MHZ) begin
					if (relocks != 8'hff) relocks <= relocks + 8'd1;
					t <= 0; st <= S_PULSE;
				end
			end
			S_LOCKED: begin
				if (locked)
					t <= 0;
				if (tick && stable && (!seen[2] || seen[1:0] != mcls)) begin
					st <= S_NOCLK;                         // clock gone or class changed
				end else if (!locked && t == 1000 * CLK_MHZ) begin
					if (relocks != 8'hff) relocks <= relocks + 8'd1;
					t <= 0; st <= S_PULSE;
				end
			end
			default: begin                                 // S_PULSE: 1 us reset, then re-evaluate
				hold_rst <= 1'b1;
				cls_valid <= 1'b0;
				if (t == CLK_MHZ)
					st <= S_NOCLK;
			end
			endcase
		end
	end
endmodule
