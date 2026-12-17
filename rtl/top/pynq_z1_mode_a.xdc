# mode_a_top: it has no pin beyond hdmi_capture_top's (constraints/pynq_z1_hdmi.xdc; the
# draft's two PMOD observation pins are gone), so this file adds no pin constraint.
# rtl/top/area.sh TOP=mode_a_top appends it to constraints/pynq_z1_hdmi.xdc.
#
# Clocks, for when timing closure starts (not applied here: the open flow's XDC reader takes
# pin and create_clock lines only, and the internal clocks are derived by nextpnr from the
# MMCM / PS7 parameters or given on its command line, as for the draft top):
#   clk_core   71.43 MHz, msys CLKOUT1 (hdmi_rx_board MSYS_CORE = 1; with TX_BUFIO msys is the bank-35 PLL, 71.67 before): h264_core, rtl/enc's
#              core-clock half, S_AXI_HP2 / HP3
#   FCLK0      90.91 MHz from the PS7 (IO PLL / 11, set by the pump at boot; ps7_init's 100 MHz before): both register blocks, cap_audio, fe_video's FCLK0 side,
#              S_AXI_HP0 / HP1, M_AXI_GP0
#   pixel      up to 148.5 MHz, recovered: fe_video's pixel side (and the passthrough)
# Asynchronous groups: clk_core <-> FCLK0 cross only through rtl/enc/enc_cdc.v
# (enc_sync, enc_cdc_bus), the index RAM (enc_idxram) and the quasi-static x_* buses of
# enc_top (docs/encoder-interface.md "Clocks and buses"); pixel <-> FCLK0 only inside
# fe_video (its FIFOs and synchronisers).
