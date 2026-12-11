// EDID proxy bench: monitor model (Python, on the HDMI OUT DDC wires) ->
// edid_proxy (+ ddc_master) -> edid_i2c (EXT = 1) -> source-side I2C master
// (Python, HDMI IN DDC). Short sim timings (I2C quarter bit 16 clocks).
// The source HPD logic is the planned hdmi_rx_board integration: HPD low
// HPD_INIT clocks after start, HPD_DROP clocks on a sink HPD change or a
// replug request, and held low while the proxy's `hold` is high (hold_en).
module edid_proxy_tb;
	localparam integer HPD_INIT = 2000, HPD_DROP = 4000;
	reg clk = 1'b0;
	always #4000 clk = ~clk;                   // 125 MHz (1 ps units)

	reg        rst = 1'b1;
	reg        sink_hpd = 1'b0, rescan = 1'b0, hold_en = 1'b1;
	reg        mon_scl_low = 1'b0, mon_sda_low = 1'b0;     // monitor model
	reg        src_scl = 1'b1, src_sda = 1'b1;             // source model (resolved levels)

	wire p_scl_low, p_sda_low;
	wire ddc_scl = ~(p_scl_low | mon_scl_low);              // HDMI OUT DDC, pulled up
	wire ddc_sda = ~(p_sda_low | mon_sda_low);

	wire [7:0]  i2c_addr, ext_data, reads;
	wire        i2c_busy, ext_en, src_sda_low, hold, replug, changed;
	wire [31:0] status;
	reg         src_hpd = 1'b0;
	edid_proxy #(.QUARTER(16), .STRETCH_MAX(20000), .TICK(50), .DEBOUNCE(10), .RETRY_GAP(60),
	             .ATTEMPTS(3), .BUSY_MAX(1000), .REPLUG_GAP(400)) dut (
		.clk(clk), .rst(rst), .sink_hpd(sink_hpd), .rescan(rescan), .src_hpd(src_hpd),
		.i2c_addr(i2c_addr), .i2c_busy(i2c_busy), .ext_en(ext_en), .ext_data(ext_data),
		.scl_in(ddc_scl), .sda_in(ddc_sda), .scl_low(p_scl_low), .sda_low(p_sda_low),
		.hold(hold), .replug(replug), .changed(changed), .status(status));
	edid_i2c #(.SIM_FILTER(1), .EXT(1)) slave (.clk(clk), .scl_in(src_scl), .sda_in(src_sda),
		.sda_low(src_sda_low), .reads(reads), .ext_en(ext_en), .ext_data(ext_data),
		.addr(i2c_addr), .busy(i2c_busy));

	// source HPD (integration model)
	reg        sink_d = 1'b0;
	reg [24:0] hpd_low = HPD_INIT;
	always @(posedge clk) begin
		sink_d <= sink_hpd;
		if (rst) hpd_low <= HPD_INIT;
		else if (sink_hpd != sink_d || replug) hpd_low <= HPD_DROP;
		else if (hpd_low != 0) hpd_low <= hpd_low - 25'd1;
		src_hpd <= !rst && (hpd_low == 0) && !(hold_en && hold);
	end

	// checks: the served EDID never changes while the source HPD is high or
	// the slave is mid-transaction; count changes and replug requests
	reg [15:0] bad_flips = 0, flips = 0, replugs = 0;
	reg        ext_en_d = 1'b0, bank_d = 1'b0;
	always @(posedge clk) begin
		ext_en_d <= ext_en;
		bank_d   <= dut.bank;
		if (!rst && (ext_en != ext_en_d || dut.bank != bank_d) && (src_hpd || i2c_busy)) bad_flips <= bad_flips + 16'd1;
		if (changed) flips <= flips + 16'd1;
		if (replug) replugs <= replugs + 16'd1;
	end
endmodule
