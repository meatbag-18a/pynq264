# OpenOCD procs for a mode A board test over JTAG (tools/boardtest/run.sh). Needs ps7_init.tcl,
# regs.tcl (the `ahb` target) and spl.tcl (cpu1_park, cpu_clean).
#   modea_pre       CPU1 parked, CPU0 halted, ps7_pre_config (PL fenced and held in reset), ps7_init
#                   with DDR: before openFPGALoader loads the mode A bitstream (as jtag/bringup.sh hp0)
#   modea_run BIN   after the bitstream: ps7_post_config, pump.bin into DDR at 0x04000000 over the
#                   AHB-AP, CPU0 cleaned and started there (as jtag/pump.tcl pump_run, without a
#                   second ps7_init over the loaded PL)
proc modea_pre {} {
    cpu1_park
    targets zynq.cpu0
    halt
    ps7_pre_config
    ps7_init 0
    set m [expr {[ps7_rd 0xF8006054] & 7}]
    echo [format "DDRC operating_mode %d (1 = normal)" $m]
    if {$m != 1} { error "DDR controller not in normal mode" }
}
proc modea_run {bin {base 0x04000000}} {
    targets zynq.cpu0
    halt
    ps7_post_config
    targets ahb
    load_image $bin $base bin
    targets zynq.cpu0
    cpu_clean
    set first [lindex [read_memory $base 32 1] 0]
    echo [format "pump loaded at 0x%08X (%d bytes), first word 0x%08X (CPU view)" $base [file size $bin] $first]
    reg pc $base
    resume
    echo "pump started"
}

set _quiet {}   ;# OpenOCD prints a script's last result: keep it empty
