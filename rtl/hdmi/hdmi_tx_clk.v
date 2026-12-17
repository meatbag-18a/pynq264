// TX clock stage (docs/phases/data/tx-B.md): a PLLE2_ADV with BANDWIDTH LOW in bank 35's CMT
// (PLLE2_ADV_X1Y2, next to HDMI OUT) cleans the TMDS input clock for the transmitter. clkin is the
// BUFG'd raw input clock (hdmi_rx_phy tclk_g), so the RX MMCM (and its DRP reprogramming, resets
// and tracking) is unchanged and RX events do not stop the TX clock. CLKOUT0 = 5 x Fin (serial),
// CLKOUT1 = Fin (pixel), each on a BUFG; tx_clock_ctrl loads the PLL class over the DRP and
// sequences reset/lock. tx_rst (tx1 domain, asynchronous assert, release after 16 tx1 clocks) is
// for the OSERDESes and the read side of tx_cdc.
//
// BUFIO = 1 (docs/phases/data/tx-D.md): the stage is the MMCME2_ADV of bank 35's CMT instead
// (MMCME2_ADV_X1Y2, LOC-pinned; the bank's PLL then makes msys, hdmi_rx_board), BANDWIDTH MMCM_BW
// (LOW by default), MMCM classes A-D (tx_clock_ctrl PRIM "MMCM", static class MMCM_INIT_CLASS =
// A: 120-240 MHz, VCO = 5 x Fin). Its CLKOUT0 (5 x Fin) feeds a BUFIO (tx5) and a BUFR / 5 (tx1),
// with the BUFR CLR / reset sequencing of tx_bufio_clk.v. tx1 then reaches clock region X1Y2 only.
module hdmi_tx_clk #(
	parameter integer CLK_MHZ    = 125,
	parameter integer INIT_CLASS = 1,       // gen_tx_pll.py INIT_CLASS: P1 = 80-160 MHz
	parameter integer BUFIO      = 0,
	parameter         MMCM_BW    = "LOW",   // BUFIO: the MMCM's BANDWIDTH and DRP table
	parameter integer MMCM_INIT_CLASS = 0   // BUFIO: gen_tables.py class in the bitstream (A)
) (
	input  wire        sysclk,
	input  wire        sys_rst,
	input  wire        clkin,               // raw TMDS clock (BUFG)
	input  wire [31:0] tmds_khz,
	input  wire        rx_valid,
	output wire        tx5,
	output wire        tx1,
	output wire        tx_rst,
	output wire        tx_ok,               // sysclk
	output wire        locked,              // sysclk (synchronised PLL LOCKED)
	output wire [1:0]  cls,
	output wire [7:0]  relocks,
	output wire [7:0]  reprograms,
	output wire        drp_error
);
	wire        pll_rst, pll_locked, x5_u, x1_u;
	wire [6:0]  daddr;
	wire [15:0] di, dout;
	wire        den, dwe, drdy;
	generate if (BUFIO) begin : mm
		// static configuration = MMCM class MMCM_INIT_CLASS (A: MULT 5, CLKOUT0 /1, CLKOUT1 /5)
		localparam integer M  = 5 << MMCM_INIT_CLASS;
		xil_mmcm #(.CLKIN_PERIOD(6.734 * (1 << MMCM_INIT_CLASS)), .DIVCLK(1), .MULT_F(M),
		           .DIV0_F(1 << MMCM_INIT_CLASS), .DIV1(M), .DIV2(5), .BANDWIDTH(MMCM_BW), .LOC_X1Y2(1))
			mmcm (.clkin(clkin), .rst(pll_rst), .clk0(x5_u), .clk1(), .clk2(), .locked(pll_locked),
			      .dclk(sysclk), .den(den), .dwe(dwe), .daddr(daddr), .di(di), .dout(dout), .drdy(drdy));
		tx_clock_ctrl #(.CLK_MHZ(CLK_MHZ), .INIT_CLASS(MMCM_INIT_CLASS), .PRIM("MMCM"), .MMCM_BW(MMCM_BW))
			ctl (.clk(sysclk), .rst(sys_rst),
			.tmds_khz(tmds_khz), .rx_valid(rx_valid), .locked_async(pll_locked), .pll_rst(pll_rst),
			.daddr(daddr), .di(di), .dout(dout), .den(den), .dwe(dwe), .drdy(drdy), .tx_ok(tx_ok),
			.cls(cls), .locked(locked), .relocks(relocks), .reprograms(reprograms), .drp_error(drp_error));
		tx_bufio_clk bck (.x5(x5_u), .tx_ok(tx_ok), .tx5(tx5), .tx1(tx1), .tx_rst(tx_rst));
	end else begin : pll
		// static configuration = class INIT_CLASS (P1: MULT 10, /2, /10)
		localparam integer M = (INIT_CLASS == 0) ? 5 : (INIT_CLASS == 1) ? 10 : (INIT_CLASS == 2) ? 20 : 40;
		localparam real    P = (INIT_CLASS == 0) ? 5.0 : (INIT_CLASS == 1) ? 6.734 : (INIT_CLASS == 2) ? 13.468 : 33.0;
		xil_pll #(.CLKIN_PERIOD(P), .DIVCLK(1), .MULT(M), .DIV0(M / 5), .DIV1(M), .BANDWIDTH("LOW"))
			pll (.clkin(clkin), .rst(pll_rst), .clk0(x5_u), .clk1(x1_u), .locked(pll_locked),
			     .dclk(sysclk), .den(den), .dwe(dwe), .daddr(daddr), .di(di), .dout(dout), .drdy(drdy));
		xil_bufg b5 (.i(x5_u), .o(tx5));
		xil_bufg b1 (.i(x1_u), .o(tx1));
		tx_clock_ctrl #(.CLK_MHZ(CLK_MHZ), .INIT_CLASS(INIT_CLASS)) ctl (.clk(sysclk), .rst(sys_rst),
			.tmds_khz(tmds_khz), .rx_valid(rx_valid), .locked_async(pll_locked), .pll_rst(pll_rst),
			.daddr(daddr), .di(di), .dout(dout), .den(den), .dwe(dwe), .drdy(drdy), .tx_ok(tx_ok),
			.cls(cls), .locked(locked), .relocks(relocks), .reprograms(reprograms), .drp_error(drp_error));
		reset_sync trs (.clk(tx1), .arst(~tx_ok), .rst(tx_rst));
	end endgenerate
endmodule
