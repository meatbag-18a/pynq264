// JTAG data register for the audio capture (on a BSCANE2 USER chain, raw
// TAP signals from xil_bscan_port; TCK domain).
// Capture-DR loads `status` (W bits) into the output shift register and the
// capture-RAM word at ctrl[31:16] into a 64-bit word register. Each shift
// moves the output register right (TDO = bit 0) and feeds the word
// register's LSB in at its top; every 64 shifts the next RAM word is loaded.
// So a scan of W + 64*K bits returns the status, then K consecutive capture
// words from address ctrl[31:16], LSB first. TDI goes through a separate
// 32-bit register: on Update-DR `ctrl` takes the last 32 bits shifted in,
// whatever the scan length (a bulk scan carries the next chunk's address
// at its end), and `ctrl_toggle` flips.
// RAM timing: the address is ctrl[31:16] outside Shift-DR; between Update-DR
// (ctrl changes) and the next Capture-DR the TAP passes Select-DR-Scan at
// least, so the synchronous RAM read has one TCK edge with a stable address
// before the capture edge. In Shift-DR the address is the next word, stable
// for 64 TCK edges before it is loaded.
module aud_jtag #(
	parameter integer W = 1536,
	parameter integer CAP_AW = 15
) (
	input  wire              tck,
	input  wire              sel,
	input  wire              capture,
	input  wire              shift,
	input  wire              update,
	input  wire              tdi,
	output wire              tdo,
	input  wire [W-1:0]      status,
	output reg  [31:0]       ctrl,
	output reg               ctrl_toggle,
	output wire [CAP_AW-1:0] mem_addr,
	input  wire [63:0]       mem_q
);
	reg [W-1:0]      osr;
	reg [63:0]       wsr;
	reg [5:0]        bc;
	reg [CAP_AW-1:0] ptr;
	reg [31:0]       tsr;
	initial begin
		ctrl = 32'd0;
		ctrl_toggle = 1'b0;
	end
	assign tdo = osr[0];
	assign mem_addr = (sel && shift) ? ptr : ctrl[16 +: CAP_AW];
	always @(posedge tck) begin
		if (sel && capture) begin
			osr <= status;
			wsr <= mem_q;
			bc  <= 6'd0;
			ptr <= ctrl[16 +: CAP_AW] + 1'b1;
		end else if (sel && shift) begin
			osr <= {wsr[0], osr[W-1:1]};
			tsr <= {tdi, tsr[31:1]};
			bc  <= bc + 6'd1;
			if (bc == 6'd63) begin
				wsr <= mem_q;
				ptr <= ptr + 1'b1;
			end else
				wsr <= {1'b0, wsr[63:1]};
		end
		if (sel && update) begin
			ctrl <= tsr;
			ctrl_toggle <= ~ctrl_toggle;
		end
	end
endmodule
