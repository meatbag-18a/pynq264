# mode_a_draft_top: the pins it has beyond hdmi_capture_top's. rtl/top/area.sh appends this
# file to constraints/pynq_z1_hdmi.xdc (the capture top's constraints, unchanged).
# PMOD JA1, JA2 (PYNQ-Z1 master XDC: ja[0] Y18, ja[1] Y19): the XOR of every h264_core output.
set_property -dict { PACKAGE_PIN Y18 IOSTANDARD LVCMOS33 } [get_ports { ja[0] }]
set_property -dict { PACKAGE_PIN Y19 IOSTANDARD LVCMOS33 } [get_ports { ja[1] }]
