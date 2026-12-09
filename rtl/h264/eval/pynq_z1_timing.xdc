# PYNQ-Z1: 125 MHz sysclk and LD0 (from the board's master XDC)
set_property -dict { PACKAGE_PIN H16 IOSTANDARD LVCMOS33 } [get_ports { clk }]
set_property -dict { PACKAGE_PIN R14 IOSTANDARD LVCMOS33 } [get_ports { led }]
create_clock -add -name sys_clk_pin -period 8.00 [get_ports { clk }]
