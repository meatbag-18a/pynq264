# OpenOCD procs: run sw/pump (build/pump/pump.bin) on CPU0 over JTAG, no SD card, no U-Boot.
# Needs ps7_init.tcl, regs.tcl (the `ahb` target), ddr.tcl (ddr_init) and spl.tcl (cpu1_park,
# cpu_clean). pump prints on UART0 (/dev/ttyUSB1, tools/serialsh.py watch); nothing comes back
# here. The SPL route (jtag/bringup.sh pump spl) uses spl.tcl's spl_run/spl_uboot instead.
#
# pump is linked for DDR at 0x04000000 (sw/pump/pump.ld): above the OCM/SCU-filter hole at
# 0-1 MB, so the CPU and the AHB-AP see DDR there whatever the OCM mapping, and the address
# the Zynq SPL jumps to (CONFIG_TEXT_BASE). pump itself remaps OCM high and sets the SCU filter
# to 0, and never touches the PL bus (0x40000000).

set PUMP_BASE 0x04000000

proc pump_run {bin {base 0x04000000}} {
    cpu1_park                   ;# CPU1 on a wfe loop in OCM, away from DDR
    ddr_init                    ;# CPU0 halted; pre_config, ps7_init with DDR, post_config
    targets ahb
    load_image $bin $base bin
    # No verify_image: it needs checksum_memory, which the AHB-AP (mem_ap) target lacks
    # ("Target ahb doesn't support checksum_memory", 2026-12-10). The first-word read-back
    # below and pump's own banner are the check.
    targets zynq.cpu0
    cpu_clean                   ;# AHB-AP writes bypass CPU0's caches; MMU/caches/L2 off, SVC
    set first [lindex [read_memory $base 32 1] 0]
    echo [format "pump loaded at 0x%08X (%d bytes), first word 0x%08X (CPU view)" $base \
        [file size $bin] $first]
    reg pc $base
    resume
    echo "pump started: watch UART0 (/dev/ttyUSB1)"
}
