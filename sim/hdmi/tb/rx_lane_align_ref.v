// Reference for sim/hdmi/lane_align_eq.sh: rtl/hdmi/rx_lane_align.v as of 73bb940 (eye map
// in flops), renamed. Not used in any build.
// Per-lane word alignment and eye centring for one TMDS data lane.
//
// The ISERDES delivers 10 bits per pixel clock with an arbitrary symbol
// boundary. A gearbox keeps {current, previous} and can take the word at
// any of the 10 bit offsets; all 10 candidates are classified in parallel.
//
// Scan: for each IDELAY tap 0..31, load the tap, wait SETTLE clocks, then
// over 2^WIN_LOG2 clocks count control tokens and invalid symbols at every
// offset. (tap, offset) is "good" when >= MIN_TOK tokens and no invalid
// symbol were seen. The longest run of good taps at one offset is the eye;
// the lane locks at its centre if it is >= MIN_EYE taps wide, else scans
// again. While locked, more than ERR_MAX invalid symbols, or no control
// token, in one window starts a new scan (re-centring on error increase).
// `rescan` forces one.
module rx_lane_align_ref #(
	parameter integer WIN_LOG2 = 16,
	parameter integer SETTLE   = 32,
	parameter integer MIN_TOK  = 64,
	parameter integer MIN_EYE  = 3,
	parameter integer ERR_MAX  = 4
) (
	input  wire       clk,
	input  wire       rst,
	input  wire       rescan,
	input  wire [9:0] raw,          // from xil_iserdes10, q[0] earliest
	output reg        dly_ld,
	output reg  [4:0] dly_tap,
	output reg  [9:0] word,         // aligned symbol
	output reg        word_ctrl,    // word is a control token
	output reg        word_invalid, // word is not a legal symbol
	output reg        locked,
	output reg  [4:0] eye_start,
	output reg  [4:0] eye_len,      // window width in taps (Phase 2 margin figure)
	output reg  [3:0] offset,
	output reg  [7:0] scans         // number of scans started (saturating)
);
	// ---- gearbox and parallel classification
	reg  [9:0] newer, older;
	wire [19:0] g = {newer, older};  // g[0] = earliest bit
	wire [9:0] cand_ctrl, cand_inv;
	genvar i;
	generate for (i = 0; i < 10; i = i + 1) begin : off
		wire [9:0] w = g[i +: 10];
		tmds_classify cl (.s(w), .is_ctrl(cand_ctrl[i]), .ctrl(), .is_terc(), .terc(), .is_vid(),
		                  .d(), .invalid(cand_inv[i]));
	end endgenerate
	reg [9:0] c_ctrl, c_inv;
	reg [99:0] g_word;         // candidate words, offset k in [10k +: 10]
	always @(posedge clk) begin
		newer  <= raw;
		older  <= newer;
		c_ctrl <= cand_ctrl;
		c_inv  <= cand_inv;
		g_word <= {g[18:9], g[17:8], g[16:7], g[15:6], g[14:5], g[13:4], g[12:3], g[11:2], g[10:1], g[9:0]};
		word         <= g_word[10*offset +: 10];
		word_ctrl    <= c_ctrl[offset];
		word_invalid <= c_inv[offset];
	end

	// ---- scan state machine
	localparam S_LOAD = 0, S_SETTLE = 1, S_COUNT = 2, S_SEARCH = 3, S_LOCK = 4;
	reg [2:0]  st;
	reg [WIN_LOG2:0] t;
	reg [4:0]  tap;
	// tap == 31, registered (timing: keeps the tap incrementer's carry chain
	// off the scan-end decode). tap only changes in S_COUNT at the window end
	// (which leaves S_COUNT), in S_LOCK or on reset, and S_COUNT is always
	// entered through S_LOAD and S_SETTLE, so tap_last equals (tap == 31)
	// whenever S_COUNT reads it: same scan, no added latency.
	reg        tap_last = 1'b0;
	always @(posedge clk)
		tap_last <= tap == 5'd31;
	reg [9:0]  bad;
	wire [319:0] good;         // good[32*offset + tap]
	wire [9:0] enough;         // >= MIN_TOK control tokens at offset
	wire st_settle_end, st_count, win_end;
	wire tok_ok0;
	generate for (i = 0; i < 10; i = i + 1) begin : cnt
		reg [7:0]  tok;
		reg [31:0] gd = 0;
		assign good[32*i +: 32] = gd;
		always @(posedge clk) begin
			if (st_settle_end)
				tok <= 0;
			else if (st_count && c_ctrl[i] && tok != 8'hff)
				tok <= tok + 8'd1;
			if (st_count && win_end)
				gd[tap] <= (tok >= MIN_TOK) && !bad[i];
		end
		assign enough[i] = tok >= MIN_TOK;
		if (i == 0) begin : t0
			assign tok_ok0 = tok >= MIN_TOK;
		end
	end endgenerate
	// search
	reg [3:0]  so;
	reg [5:0]  sp;         // 0..32
	reg [31:0] row;        // good taps of offset `so`, shifted down as sp advances
	reg [5:0]  run, best_len;
	reg [4:0]  run_start, best_start;
	reg [3:0]  best_off;
	assign st_settle_end = (st == S_SETTLE) && (t == SETTLE);
	assign st_count = (st == S_COUNT);
	assign win_end = t[WIN_LOG2];
	// lock monitor
	reg [7:0]  mon_err;
	reg        mon_tok;

	always @(posedge clk) begin
		dly_ld <= 1'b0;
		if (rst) begin
			st <= S_LOAD; tap <= 0; locked <= 0; offset <= 0; scans <= 0;
			eye_len <= 0; eye_start <= 0; dly_tap <= 0;
		end else begin
			case (st)
			S_LOAD: begin
				dly_tap <= tap;
				dly_ld  <= 1'b1;
				t  <= 0;
				st <= S_SETTLE;
				if (tap == 0 && scans != 8'hff)
					scans <= scans + 8'd1;
			end
			S_SETTLE: begin
				t <= t + 1;
				if (t == SETTLE) begin
					t   <= 0;
					bad <= 0;
					st <= S_COUNT;
				end
			end
			S_COUNT: begin
				t <= t + 1;
				bad <= bad | c_inv;
				if (win_end) begin
					tap <= tap + 5'd1;
					if (tap_last) begin
						st <= S_SEARCH;
						so <= 0; sp <= 0; run <= 0; best_len <= 0;
						row <= {(tok_ok0 && !bad[0]), good[30:0]};
					end else
						st <= S_LOAD;
				end
			end
			S_SEARCH: begin
				// walk offsets 0..9, taps 0..31 (sp == 32 closes the run)
				if (sp < 32 && row[0]) begin
					if (run == 0)
						run_start <= sp[4:0];
					run <= run + 6'd1;
				end else begin
					if (run > best_len) begin
						best_len   <= run;
						best_start <= run_start;
						best_off   <= so;
					end
					run <= 0;
				end
				row <= row >> 1;
				if (sp == 32) begin
					sp <= 0;
					if (so == 9)
						st <= S_LOCK;
					so  <= so + 4'd1;
					if (so != 9)
						row <= good[32*(so + 1) +: 32];
				end else
					sp <= sp + 6'd1;
			end
			S_LOCK: begin
				if (!locked) begin
					if (best_len >= MIN_EYE) begin
						locked    <= 1'b1;
						offset    <= best_off;
						eye_start <= best_start;
						eye_len   <= best_len[4:0];
						dly_tap   <= best_start + best_len[5:1];
						dly_ld    <= 1'b1;
						t <= 0; mon_err <= 0; mon_tok <= 0;
					end else begin
						tap <= 0;
						st  <= S_LOAD;
					end
				end else begin
					t <= t + 1;
					if (word_invalid && mon_err != 8'hff)
						mon_err <= mon_err + 8'd1;
					if (word_ctrl)
						mon_tok <= 1'b1;
					if (t[WIN_LOG2]) begin
						t <= 0; mon_err <= 0; mon_tok <= 0;
						if (mon_err > ERR_MAX || !mon_tok) begin
							locked <= 1'b0;
							tap <= 0;
							st  <= S_LOAD;
						end
					end
					if (rescan) begin
						locked <= 1'b0;
						tap <= 0;
						st  <= S_LOAD;
					end
				end
			end
			default: st <= S_LOAD;
			endcase
		end
	end
endmodule
