# PYNQ-Z1: sysclk pin, LD0 and LD1 (from the board's master XDC). For the
# h264_core harness (h264_core_timing_top.v): the clock is constrained at
# 100 MHz, the mode A core's target (the board's oscillator is 125 MHz).
set_property -dict { PACKAGE_PIN H16 IOSTANDARD LVCMOS33 } [get_ports { clk }]
set_property -dict { PACKAGE_PIN R14 IOSTANDARD LVCMOS33 } [get_ports { led[0] }]
set_property -dict { PACKAGE_PIN P14 IOSTANDARD LVCMOS33 } [get_ports { led[1] }]
create_clock -add -name sys_clk_pin -period 10.00 [get_ports { clk }]
