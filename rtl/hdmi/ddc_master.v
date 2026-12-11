// I2C master for HDMI OUT's DDC (E-DDC reads of the monitor's EDID),
// byte-level commands, standard mode (QUARTER = 313 clocks at 125 MHz:
// SCL low 5 us / high 5 us, ~100 kHz). Open-drain: scl_low/sda_low pull the
// pads low (xil_iobuf_od), scl_in/sda_in are the pad levels. Inputs are
// synchronised and need FILT stable clocks to change. Clock stretching is
// honoured; SCL held low longer than STRETCH_MAX clocks ends the command
// with tmo. Single master (no arbitration).
//   cmd 0 START (or repeated START), 1 STOP,
//       2 WRITE wdata (nack = slave did not acknowledge),
//       3 READ -> rdata, acknowledged when rd_ack (NACK on the last byte).
// go is accepted when !busy; done pulses for one clock with the results.
module ddc_master #(
	parameter integer QUARTER     = 313,
	parameter integer STRETCH_MAX = 1250000,   // 10 ms
	parameter integer FILT        = 8
) (
	input  wire       clk,
	input  wire       rst,
	input  wire       go,
	input  wire [1:0] cmd,
	input  wire [7:0] wdata,
	input  wire       rd_ack,
	output wire       busy,
	output reg        done,
	output reg  [7:0] rdata,
	output reg        nack,
	output reg        tmo,
	input  wire       scl_in,
	input  wire       sda_in,
	output reg        scl_low,
	output reg        sda_low
);
	localparam [8:0]  QW = QUARTER - 1;
	localparam [20:0] SW = STRETCH_MAX;
	localparam [1:0] C_START = 2'd0, C_STOP = 2'd1, C_WRITE = 2'd2, C_READ = 2'd3;

	// ---- input synchronisers + stability filter
	reg [1:0] scl_s = 2'b11, sda_s = 2'b11;
	reg [3:0] scl_c = 0, sda_c = 0;
	reg scl = 1'b1, sda = 1'b1;
	always @(posedge clk) begin
		scl_s <= {scl_s[0], scl_in};
		sda_s <= {sda_s[0], sda_in};
		if (scl_s[1] == scl) scl_c <= 0;
		else if (scl_c == FILT - 1) begin scl <= scl_s[1]; scl_c <= 0; end
		else scl_c <= scl_c + 4'd1;
		if (sda_s[1] == sda) sda_c <= 0;
		else if (sda_c == FILT - 1) begin sda <= sda_s[1]; sda_c <= 0; end
		else sda_c <= sda_c + 4'd1;
	end

	// ---- sequencer. Each step: drive the lines, then wait `q` quarter
	// periods (and, after releasing SCL, for SCL to read high).
	localparam [3:0] S_IDLE = 0,
		S_ST0 = 1, S_ST1 = 2, S_ST2 = 3, S_ST3 = 4,          // START
		S_SP0 = 5, S_SP1 = 6, S_SP2 = 7,                     // STOP
		S_B0 = 8, S_B1 = 9, S_B2 = 10, S_B3 = 11,            // one bit
		S_END = 12;
	reg [3:0]  st = S_IDLE;
	reg [1:0]  c;
	reg [8:0]  sh;            // bits out (MSB first; 1 = release), 9 with the ACK slot
	reg [8:0]  rx;
	reg [3:0]  bitn;
	reg [1:0]  q;             // quarters left in this step
	reg [8:0]  qc;            // clocks left in this quarter
	reg        wscl;          // waiting for SCL high
	reg [20:0] sc;            // stretch counter
	assign busy = (st != S_IDLE);
	wire tick = (qc == 0) && (q == 0) && !(wscl && !scl);
	initial begin scl_low = 0; sda_low = 0; done = 0; nack = 0; tmo = 0; rdata = 0; end

	always @(posedge clk) begin
		done <= 1'b0;
		// timer
		if (wscl && !scl) begin
			if (sc == SW) begin
				st <= S_END; tmo <= 1'b1; wscl <= 1'b0; q <= 0; qc <= 0;
			end else sc <= sc + 21'd1;
		end else begin
			wscl <= 1'b0;
			if (qc != 0) qc <= qc - 9'd1;
			else if (q != 0) begin q <= q - 2'd1; qc <= QW; end
		end
		if (rst) begin
			st <= S_IDLE; scl_low <= 1'b0; sda_low <= 1'b0; q <= 0; qc <= 0; wscl <= 1'b0;
		end else case (st)
		S_IDLE: if (go) begin
			c <= cmd; nack <= 1'b0; tmo <= 1'b0; bitn <= 0; sc <= 0;
			sh <= (cmd == C_WRITE) ? {wdata, 1'b1} : {8'hff, ~rd_ack};
			case (cmd)
			C_START: st <= S_ST0;
			C_STOP:  st <= S_SP0;
			default: st <= S_B0;
			endcase
		end
		// START: SDA released, 1Q, SCL released (high), 2Q, SDA low, 2Q, SCL low, 1Q
		S_ST0: begin sda_low <= 1'b0; q <= 2'd1; qc <= 0; st <= S_ST1; end
		S_ST1: if (tick) begin scl_low <= 1'b0; wscl <= 1'b1; sc <= 0; q <= 2'd2; qc <= 0; st <= S_ST2; end
		S_ST2: if (tick) begin sda_low <= 1'b1; q <= 2'd2; qc <= 0; st <= S_ST3; end
		S_ST3: if (tick) begin scl_low <= 1'b1; q <= 2'd1; qc <= 0; st <= S_END; end
		// STOP: SCL low, SDA low, 2Q, SCL released (high), 2Q, SDA released, 2Q (bus free)
		S_SP0: begin scl_low <= 1'b1; sda_low <= 1'b1; q <= 2'd2; qc <= 0; st <= S_SP1; end
		S_SP1: if (tick) begin scl_low <= 1'b0; wscl <= 1'b1; sc <= 0; q <= 2'd2; qc <= 0; st <= S_SP2; end
		S_SP2: if (tick) begin sda_low <= 1'b0; q <= 2'd2; qc <= 0; st <= S_END; end
		// bit: SCL low, data after 1Q, SCL released after 2Q, sample 1Q after SCL high, SCL low 2Q after
		S_B0: begin scl_low <= 1'b1; q <= 2'd1; qc <= 0; st <= S_B1; end
		S_B1: if (tick) begin sda_low <= ~sh[8]; q <= 2'd1; qc <= 0; st <= S_B2; end
		S_B2: if (tick) begin scl_low <= 1'b0; wscl <= 1'b1; sc <= 0; q <= 2'd1; qc <= 0; st <= S_B3; end
		S_B3: if (tick) begin
			rx <= {rx[7:0], sda};
			sh <= {sh[7:0], 1'b1};
			q <= 2'd1; qc <= 0;
			if (bitn == 4'd8) st <= S_END;
			else begin bitn <= bitn + 4'd1; st <= S_B0; end
		end
		// end: after a byte SCL goes low and stays low (an ACK we drive is
		// released 1Q into the next bit, or kept by a STOP); after a timeout
		// both lines are released
		S_END: if (tick) begin
			if (tmo) begin scl_low <= 1'b0; sda_low <= 1'b0; end
			else if (c == C_WRITE || c == C_READ) scl_low <= 1'b1;
			if (c == C_WRITE) nack <= rx[0];
			if (c == C_READ) rdata <= rx[8:1];
			done <= 1'b1;
			st <= S_IDLE;
		end
		default: st <= S_IDLE;
		endcase
	end
endmodule
