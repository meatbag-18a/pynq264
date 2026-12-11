// Three-channel encoder harness plus a classifier on channel 0's output.
module tmds_encode_tb (
	input  wire       clk,
	input  wire [2:0] mode,
	input  wire [7:0] d0, d1, d2,
	input  wire [1:0] c0, c1, c2,
	input  wire [3:0] t0, t1, t2,
	output wire [9:0] q0, q1, q2,
	input  wire [9:0] cls_in,
	output wire       cls_is_ctrl, cls_is_terc, cls_is_vid, cls_invalid,
	output wire [1:0] cls_ctrl,
	output wire [3:0] cls_terc,
	output wire [7:0] cls_d
);
	tmds_encode #(.CHANNEL(0)) e0 (.clk(clk), .mode(mode), .d(d0), .c(c0), .terc(t0), .q(q0));
	tmds_encode #(.CHANNEL(1)) e1 (.clk(clk), .mode(mode), .d(d1), .c(c1), .terc(t1), .q(q1));
	tmds_encode #(.CHANNEL(2)) e2 (.clk(clk), .mode(mode), .d(d2), .c(c2), .terc(t2), .q(q2));
	tmds_classify cl (.s(cls_in), .is_ctrl(cls_is_ctrl), .ctrl(cls_ctrl), .is_terc(cls_is_terc),
		.terc(cls_terc), .is_vid(cls_is_vid), .d(cls_d), .invalid(cls_invalid));
endmodule
