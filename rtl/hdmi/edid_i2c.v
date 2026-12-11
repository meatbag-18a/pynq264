// DDC slave for HDMI IN: a 256-byte EDID "EEPROM" at I2C address 0x50
// (edid.hex), with sequential reads that wrap at 256 and writes of the
// word offset. Writes to the E-DDC segment pointer (0x30) are acknowledged
// and ignored (segment 0 only). Runs on a fast system clock; SCL/SDA are
// synchronised and glitch-filtered (FILTER clocks of stability, ~100 ns at
// 125 MHz). sda_low drives the open-drain SDA pad low.
// EXT = 1 (EDID proxy): bytes come from ext_data (a synchronous read of
// address `addr` by edid_proxy, valid one clock after addr changes) while
// ext_en is high, else from the ROM (the fallback); busy is high during a
// transaction. EXT = 0 ignores ext_en/ext_data (leave them unconnected).
module edid_i2c #(
	parameter integer SIM_FILTER = 0,
	parameter integer EXT        = 0
) (
	input  wire clk,
	input  wire scl_in,
	input  wire sda_in,
	output reg  sda_low,
	output reg  [7:0] reads,     // bytes read by the source (saturating), for status
	input  wire ext_en,
	input  wire [7:0] ext_data,
	output wire [7:0] addr,
	output wire busy
);
	localparam integer FILTER = SIM_FILTER ? 2 : 12;
	reg [7:0] rom [0:255];
	initial $readmemh("edid.hex", rom);

	reg [2:0] scl_s = 3'b111, sda_s = 3'b111;
	reg [3:0] scl_c = 0, sda_c = 0;
	reg scl = 1, sda = 1, scl_d = 1, sda_d = 1;
	always @(posedge clk) begin
		scl_s <= {scl_s[1:0], scl_in};
		sda_s <= {sda_s[1:0], sda_in};
		if (scl_s[2] != scl) begin
			scl_c <= scl_c + 4'd1;
			if (scl_c == FILTER) begin scl <= scl_s[2]; scl_c <= 0; end
		end else scl_c <= 0;
		if (sda_s[2] != sda) begin
			sda_c <= sda_c + 4'd1;
			if (sda_c == FILTER) begin sda <= sda_s[2]; sda_c <= 0; end
		end else sda_c <= 0;
		scl_d <= scl;
		sda_d <= sda;
	end
	wire start = scl && scl_d && sda_d && !sda;
	wire stop  = scl && scl_d && !sda_d && sda;
	wire rise  = scl && !scl_d;
	wire fall  = !scl && scl_d;

	localparam S_IDLE = 0, S_ADDR = 1, S_AACK = 2, S_WDATA = 3, S_WACK = 4, S_RDATA = 5, S_RACK = 6;
	reg [2:0] st = S_IDLE;
	reg [3:0] bitc;
	reg [7:0] sh;
	reg [7:0] ptr = 0;
	reg rw, seg, first_w, cont;
	wire [7:0] byte_at = (EXT != 0 && ext_en) ? ext_data : rom[ptr];
	assign addr = ptr;
	assign busy = (st != S_IDLE);
	initial begin
		sda_low = 0;
		reads = 0;
	end
	always @(posedge clk) begin
		if (start) begin
			st <= S_ADDR; bitc <= 0; sda_low <= 0;
		end else if (stop) begin
			st <= S_IDLE; sda_low <= 0;
		end else if (rise) begin
			case (st)
			S_ADDR, S_WDATA: begin sh <= {sh[6:0], sda}; bitc <= bitc + 4'd1; end
			S_RDATA: bitc <= bitc + 4'd1;
			S_RACK: cont <= !sda;
			default: ;
			endcase
		end else if (fall) begin
			case (st)
			S_ADDR: if (bitc == 8) begin
				if (sh[7:1] == 7'h50 || (sh[7:1] == 7'h30 && !sh[0])) begin
					sda_low <= 1; st <= S_AACK; rw <= sh[0]; seg <= (sh[7:1] == 7'h30);
				end else
					st <= S_IDLE;
			end
			S_AACK: begin
				bitc <= 0;
				if (rw) begin
					st <= S_RDATA; sh <= byte_at; sda_low <= ~byte_at[7];
				end else begin
					st <= S_WDATA; sda_low <= 0; first_w <= 1;
				end
			end
			S_WDATA: if (bitc == 8) begin
				sda_low <= 1; st <= S_WACK;
				if (first_w && !seg) ptr <= sh;
				first_w <= 0;
			end
			S_WACK: begin sda_low <= 0; st <= S_WDATA; bitc <= 0; end
			S_RDATA: if (bitc == 8) begin
				sda_low <= 0; st <= S_RACK; ptr <= ptr + 8'd1;
				if (reads != 8'hff) reads <= reads + 8'd1;
			end else
				sda_low <= ~sh[7 - bitc];
			S_RACK: if (cont) begin
				st <= S_RDATA; bitc <= 0; sh <= byte_at; sda_low <= ~byte_at[7];
			end else
				st <= S_IDLE;
			default: ;
			endcase
		end
	end
endmodule
