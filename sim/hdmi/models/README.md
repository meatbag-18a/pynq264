Behavioural stand-ins for the Xilinx primitives the HDMI RTL instantiates,
written for these benches only (Vivado's unisims are not used). They model
just the configurations the wrappers use: OSERDESE2/ISERDESE2 DDR 10-bit
master/slave, IDELAYE2 VAR_LOAD (78 ps/tap transport delay), IDELAYCTRL,
IBUFDS(_DIFF_OUT), OBUFDS, BUFG. Pipeline latencies differ from silicon;
the RX logic aligns words itself, so the benches do not depend on them.
