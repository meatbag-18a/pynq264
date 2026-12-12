// Smoke bench for rtl/top/fe_standin.v (an area stand-in, not functional logic): two copies
// on the same clocks and inputs; `dvt` / `dco` XOR single bits into copy b's video tap and
// core outputs, so the test can show that the observation outputs depend on the inputs.
module fe_standin_tb (
	input  wire         clk_px, clk_ps, clk_core,
	input  wire         rst_core,
	input  wire [27:0]  vtap,
	input  wire [52:0]  vmode,
	input  wire [326:0] core_out,
	input  wire [27:0]  dvt,
	input  wire [326:0] dco,
	output wire [2:0]   obs_a, obs_b,       // {core, ps, px}
	output wire [234:0] core_in
);
	fe_standin a (.clk_px(clk_px), .vtap(vtap), .vmode(vmode), .clk_ps(clk_ps), .clk_core(clk_core),
		.rst_core(rst_core), .core_in(core_in), .core_out(core_out),
		.obs_px(obs_a[0]), .obs_ps(obs_a[1]), .obs_core(obs_a[2]));
	fe_standin b (.clk_px(clk_px), .vtap(vtap ^ dvt), .vmode(vmode), .clk_ps(clk_ps), .clk_core(clk_core),
		.rst_core(rst_core), .core_in(), .core_out(core_out ^ dco),
		.obs_px(obs_b[0]), .obs_ps(obs_b[1]), .obs_core(obs_b[2]));
endmodule
