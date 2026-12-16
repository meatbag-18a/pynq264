// Bench for rtl/hdmi/hpd_seq.vh (source HPD sequencing in hdmi_rx_board).
// Four copies, each "configured" at time 0 (register init values), driven by
// the cocotb test with its own stimulus. Times scaled: 1 ms = MS clocks.
module hpd_seq_u #(
	parameter integer PASSTHROUGH = 1,
	parameter integer HPD_CFG_LOW = 125000000,
	parameter integer HPD_DROP = 25000000,
	parameter integer HPD_AUTOKICK = 0,
	parameter integer HPD_AUTOKICK_GAP = 500000000,
	parameter integer HPD_QUAL = 12375000
) (
	input  wire sysclk,
	input  wire hpd_kick, sink_hpd, edid_hold, edid_replug, hpdq_en,
	output wire hpd
);
	`include "hpd_seq.vh"
	assign hpd = hpd_out;
endmodule

module hpd_seq_tb #(
	parameter integer MS = 50,                 // clocks per scaled millisecond
	parameter integer HPD_AUTOKICK = 1,
	parameter integer GAP_MS = 4000,
	parameter integer HPDQ = 1,                // sink HPD qualification on (hpdq mode bit)
	parameter integer QUAL_MS = 99
) (
	input  wire [3:0] kick, sink, hold, replug,  // per instance
	output wire [3:0] hpd,
	output reg  [31:0] cyc,
	output wire [7:0]  p_autokick,
	output wire [15:0] p_ms,
	output wire [31:0] p_gap_ms,
	output wire [7:0]  p_hpdq,
	output wire [15:0] p_qual_ms
);
	reg sysclk = 0;
	always #4000 sysclk = ~sysclk;             // 125 MHz (ps timescale)
	initial cyc = 0;
	always @(posedge sysclk) cyc <= cyc + 1;
	assign p_autokick = HPD_AUTOKICK;
	assign p_ms = MS;
	assign p_gap_ms = GAP_MS;
	assign p_hpdq = HPDQ;
	assign p_qual_ms = QUAL_MS;
	genvar g;
	generate for (g = 0; g < 4; g = g + 1) begin : u
		hpd_seq_u #(.PASSTHROUGH(1), .HPD_CFG_LOW(1000 * MS), .HPD_DROP(200 * MS),
			.HPD_AUTOKICK(HPD_AUTOKICK), .HPD_AUTOKICK_GAP(GAP_MS * MS), .HPD_QUAL(QUAL_MS * MS)) i (.sysclk(sysclk),
			.hpd_kick(kick[g]), .sink_hpd(sink[g]), .edid_hold(hold[g]), .edid_replug(replug[g]),
			.hpdq_en(HPDQ != 0), .hpd(hpd[g]));
	end endgenerate
endmodule
