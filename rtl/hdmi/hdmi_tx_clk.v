// TX clock stage (docs/phases/data/tx-B.md): a PLLE2_ADV with BANDWIDTH LOW in bank 35's CMT
// (PLLE2_ADV_X1Y2, next to HDMI OUT) cleans the TMDS input clock for the transmitter. clkin is the
// BUFG'd raw input clock (hdmi_rx_phy tclk_g), so the RX MMCM (and its DRP reprogramming, resets
// and tracking) is unchanged and RX events do not stop the TX clock. CLKOUT0 = 5 x Fin (serial),
// CLKOUT1 = Fin (pixel), each on a BUFG; tx_clock_ctrl loads the PLL class over the DRP and
// sequences reset/lock. tx_rst (tx1 domain, asynchronous assert, release after 16 tx1 clocks) is
// for the OSERDESes and the read side of tx_cdc.
module hdmi_tx_clk #(
	parameter integer CLK_MHZ    = 125,
	parameter integer INIT_CLASS = 1        // gen_tx_pll.py INIT_CLASS: P1 = 80-160 MHz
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
	// static configuration = class INIT_CLASS (P1: MULT 10, /2, /10)
	localparam integer M = (INIT_CLASS == 0) ? 5 : (INIT_CLASS == 1) ? 10 : (INIT_CLASS == 2) ? 20 : 40;
	localparam real    P = (INIT_CLASS == 0) ? 5.0 : (INIT_CLASS == 1) ? 6.734 : (INIT_CLASS == 2) ? 13.468 : 33.0;
	wire        pll_rst, pll_locked, x5_u, x1_u;
	wire [6:0]  daddr;
	wire [15:0] di, dout;
	wire        den, dwe, drdy;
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
endmodule
