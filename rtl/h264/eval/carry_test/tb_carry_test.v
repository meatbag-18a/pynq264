// RTL check of the carry test design itself (iverilog): the units agree with
// their references from power-up on, BTN0 makes the checker fail, BTN1 clears
// it. Run: iverilog -g2005 -o /tmp/tb tb_carry_test.v carry_test_top.v && vvp /tmp/tb
`timescale 1ns / 1ps
module tb_carry_test;
	reg clk = 1'b0;
	reg [1:0] btn = 2'b00;
	wire [3:0] led;
	carry_test_top dut (.clk(clk), .btn(btn), .led(led));
	always #4 clk = ~clk;
	integer fails = 0;
	initial begin
		// FPGA flip-flops without an init value come up 0
		dut.div = 0; dut.ce = 0; dut.btn_s0 = 0; dut.btn_s1 = 0; dut.lfsr = 0;
		dut.a = 0; dut.b = 0; dut.c = 0; dut.d = 0; dut.cin = 0; dut.f = 0;
		dut.cnt0 = 0; dut.cnt1 = 0; dut.cnt2 = 0; dut.cnt3 = 0;
		dut.rcnt0 = 0; dut.rcnt1 = 0; dut.rcnt2 = 0; dut.rcnt3 = 0;
		dut.ext_q = 0; dut.rext_q = 0; dut.add_q = 0; dut.addc_q = 0; dut.sub_q = 0;
		dut.tree_q = 0; dut.shx_q = 0; dut.shx_x = 0; dut.acc_q = 0; dut.l6_q = 0;
		dut.nar_q = 0; dut.rnar_q = 0;
		dut.radd_q = 0; dut.raddc_q = 0; dut.rsub_q = 0; dut.rtree_q = 0; dut.rshx_q = 0;
		dut.racc_q = 0; dut.rl6_q = 0; dut.lt_q = 0; dut.rlt_q = 0;
		dut.err = 0; dut.mm = 0; dut.beat = 0;
		repeat (16 * 3000) @(posedge clk);
		if (led[2] !== 1'b0 || led[1] !== 1'b1) begin
			$display("FAIL: mismatch in normal running (led %b)", led); fails = fails + 1;
		end
		btn[0] = 1'b1;
		repeat (16 * 4) @(posedge clk);
		btn[0] = 1'b0;
		repeat (16 * 4) @(posedge clk);
		if (led[2] !== 1'b1) begin
			$display("FAIL: BTN0 did not set the error LED"); fails = fails + 1;
		end
		btn[1] = 1'b1;
		repeat (8) @(posedge clk);
		btn[1] = 1'b0;
		repeat (16 * 100) @(posedge clk);
		if (led[2] !== 1'b0 || led[1] !== 1'b1) begin
			$display("FAIL: BTN1 did not clear the error LED (led %b)", led); fails = fails + 1;
		end
		if (fails == 0) $display("PASS: 3000 steps without mismatch, BTN0 detected, BTN1 clears");
		$finish;
	end
endmodule
