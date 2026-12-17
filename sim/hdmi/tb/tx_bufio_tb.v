// tx_bufio bench (docs/phases/data/tx-D.md): the TX_BUFIO serialiser clocking end to end.
//   x5 source (the TX MMCM's CLKOUT0): x5_mode 0 = stopped (MMCM in reset), 1 = unclean (random
//   runt pulses: an MMCM output before LOCKED), 2 = clean, period T5.
//   tx_bufio_clk (BUFIO + BUFR / 5 + reset sync) -> tx_cdc read side -> hdmi_tx_phy (OREG, OSERDES
//   models) -> serial lanes, decoded here: each lane is sampled T5/4 after every x5 edge, and a
//   word is emitted (wtog toggles) whenever the clock lane's last ten bits are its 0000011111.
//   The write side: a 30-bit counter on wclk (the repeater's clock, same mean period 5 x T5).
// Checker (counters for cocotb):
//   err_align  a tx1 (CLKDIV) rising edge not in the time step of a tx5 (CLK) rising edge
//   err_width  a tx1 high pulse other than 2 x T5 (unless cut by CLR), or a low gap shorter than
//              3 x T5: a runt or wrong divide on CLKDIV
//   err_rst    tx_rst released other than in the time step of a tx1 rising edge
module tx_bufio_tb #(
	parameter integer T5      = 1350,     // ps (740.7 MHz; tx1 / wclk 148.15 MHz)
	parameter         DIV     = "5",
	parameter integer USE_CLR = 1
) (
	input  wire        wclk,
	input  wire        wrst,
	input  wire [1:0]  x5_mode,
	input  wire        tx_ok,
	output reg  [29:0] w,
	output reg         wtog,
	output wire        run,
	output wire [7:0]  slips,
	output reg  [15:0] err_align, err_width, err_rst,
	output wire        tx_rst,
	output wire        tx1
);
	// ---- x5 source
	reg x5 = 1'b0;
	initial forever begin
		case (x5_mode)
		2'd2:    begin #(T5 / 2) x5 = 1'b1; #(T5 - T5 / 2) x5 = 1'b0; end
		2'd1:    begin #(100 + {$random} % 800) x5 = 1'b1; #(100 + {$random} % 800) x5 = 1'b0; end
		default: begin #(1 + {$random} % T5) x5 = 1'b0; end   // stopped; restarts at a random phase
		endcase
	end

	// ---- DUT
	wire tx5;
	tx_bufio_clk #(.DIV(DIV), .USE_CLR(USE_CLR)) bck (.x5(x5), .tx_ok(tx_ok), .tx5(tx5), .tx1(tx1),
		.tx_rst(tx_rst));
	reg [29:0] cnt = 0;
	always @(posedge wclk) cnt <= cnt + 30'd1;
	wire [29:0] q;
	tx_cdc cdc (.wclk(wclk), .wrst(wrst), .d(cnt), .rclk(tx1), .rrst(tx_rst), .q(q), .run(run), .slips(slips));
	wire       clk_p, clk_n;
	wire [2:0] d_p, d_n;
	hdmi_tx_phy txp (.clk_x5(tx5), .clk_x1(tx1), .rst(tx_rst), .q0(q[9:0]), .q1(q[19:10]), .q2(q[29:20]),
		.clk_p(clk_p), .clk_n(clk_n), .d_p(d_p), .d_n(d_n));

	// ---- serial decoder
	reg [9:0] s0 = 0, s1 = 0, s2 = 0, sc = 0;
	initial begin w = 0; wtog = 0; end
	always @(tx5) begin
		#(T5 / 4);
		s0 = {d_p[0], s0[9:1]};
		s1 = {d_p[1], s1[9:1]};
		s2 = {d_p[2], s2[9:1]};
		sc = {clk_p, sc[9:1]};
		if (sc == 10'b0000011111) begin
			w = {s2, s1, s0};
			wtog = ~wtog;
		end
	end

	// ---- clock / reset checker
	time t5r = 0, t1r = 0, t1f = 0;
	reg  seen_f = 1'b0;
	initial begin err_align = 0; err_width = 0; err_rst = 0; end
	always @(posedge tx5) t5r = $time;
	always @(posedge tx1) begin
		if ($time != t5r) err_align = err_align + 1;
		if (seen_f && ($time - t1f) < 3 * T5) err_width = err_width + 1;
		t1r = $time;
	end
	always @(negedge tx1) begin
		if (!(USE_CLR && bck.clr) && ($time - t1r) != 2 * T5) err_width = err_width + 1;
		t1f = $time;
		seen_f = !(USE_CLR && bck.clr);
	end
	always @(negedge tx_rst) if ($time != t1r) err_rst = err_rst + 1;
endmodule
