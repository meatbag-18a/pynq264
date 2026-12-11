# OpenOCD procs: run U-Boot SPL, then U-Boot proper, over JTAG (no SD card). Needs
# ps7_init.tcl and regs.tcl (for the `ahb` target). Watch the console on /dev/ttyUSB1
# (tools/serialsh.py watch) while these run: SPL and U-Boot print there, nothing comes back here.
#
# In JTAG boot mode the boot ROM leaves CPU0 parked and the OCM in its reset mapping (192 KB low
# at 0x0, 64 KB high). The SPL is linked for OCM at 0x0, like the FSBL the boot ROM would load.
# It runs the vendored ps7_init itself (MIO, PLLs, DDR), then "boots from RAM" (BOOT_DEVICE_RAM
# in JTAG mode): it jumps to 0x4000000, where spl_run left a `b .`; spl_uboot then loads U-Boot
# proper there and restarts CPU0 on it.

# Before jumping into freshly loaded code: the loads go through the AHB-AP straight to memory,
# past CPU0's caches, and an earlier SPL/U-Boot leaves the MMU, I-cache, branch predictor (and
# maybe L2) on. Without this, U-Boot proper ran stale instructions and trapped (Undefined mode at
# 0x40) on the first try (2026-12-09).
proc cpu_clean {} {
    arm mcr 15 0 7 5 0 0            ;# ICIALLU
    arm mcr 15 0 7 5 6 0            ;# BPIALL
    set s [arm mrc 15 0 1 0 0]      ;# SCTLR: MMU, D-cache, branch prediction, I-cache off
    arm mcr 15 0 1 0 0 [expr {$s & ~((1 << 12) | (1 << 11) | (1 << 2) | 1)}]
    mww 0xF8F02100 0                ;# PL310 L2 cache controller off
    reg cpsr 0x1D3                  ;# SVC, IRQ/FIQ masked
}

# CPU1: once a Linux has run, CPU1 keeps executing that kernel's code from DDR (the boot ROM
# parks it only at power-up). When the next JTAG session overwrites DDR it crashes into the high
# vectors at 0xFFFF0000 and runs junk; once it reprogrammed UART0 to ~28.6 kbaud right after
# U-Boot's relocation (2026-12-09). Park it on a wfe loop in OCM. Linux starts CPU1 itself by
# resetting it through the SLCR (zynq_cpun_start), so it needn't be in the boot ROM's loop.
proc cpu1_park {} {
    targets zynq.cpu1
    halt
    cpu_clean
    targets ahb
    ahb mww 0xFFFFF000 0xE320F002      ;# wfe
    ahb mww 0xFFFFF004 0xEAFFFFFD      ;# b 0xFFFFF000
    targets zynq.cpu1
    reg pc 0xFFFFF000
    resume
    targets zynq.cpu0
}

proc spl_ocm_default {} {
    # undo what memtest (or a previous U-Boot) changed: OCM low, SCU filter from 1 MB
    mww 0xF8000008 0xDF0D
    mww 0xF8000910 0x18
    mww 0xF8000004 0x767B
    mww 0xF8F00040 0x00100000
}

proc spl_run {spl} {
    cpu1_park
    targets zynq.cpu0
    halt
    cpu_clean
    ps7_pre_config
    spl_ocm_default
    targets ahb
    load_image $spl 0x0 bin
    # In JTAG mode the SPL "boots from RAM": with no image header it jumps to CONFIG_TEXT_BASE
    # (0x4000000) as a raw U-Boot. DDR keeps its contents through the SPL's DDR re-init, so
    # without this it runs whatever an earlier session left there (seen once: the old U-Boot).
    # A `b .` makes it park there until spl_uboot loads the real one.
    catch {ahb mww 0x4000000 0xEAFFFFFE}
    targets zynq.cpu0
    set first [lindex [read_memory 0x0 32 1] 0]
    echo [format "SPL loaded, first word 0x%08X (CPU view)" $first]
    reg pc 0x0
    resume
}

proc spl_uboot {ubin {base 0x4000000}} {
    targets zynq.cpu0
    halt
    echo "CPU0 stopped: [reg pc]"
    targets ahb
    load_image $ubin $base bin
    targets zynq.cpu0
    cpu_clean
    reg pc $base
    resume
    echo [format "U-Boot proper started at 0x%08X" $base]
}

# Linux over JTAG: after spl_run (the SPL has set up DDR and parked), load the DTB, the kernel,
# the initramfs and boot/jtag-boot.cmd's script, then U-Boot proper, whose JTAG autoboot sources
# the script at 0x3000000 (2 s countdown). Addresses: boot/jtag-boot.cmd.
proc spl_linux {ubin dtb uimage initrd scr} {
    targets zynq.cpu0
    halt
    echo "CPU0 stopped: [reg pc]"
    targets ahb
    foreach {f a} [list $dtb 0x1F00000 $uimage 0x2080000 $scr 0x3000000 $initrd 0x5000000 $ubin 0x4000000] {
        if {$f eq "-"} continue   ;# no separate DTB (FIT kernel)
        set t0 [clock milliseconds]
        load_image $f $a bin
        set ms [expr {[clock milliseconds] - $t0}]; if {$ms < 1} { set ms 1 }   ;# Jim Tcl: no max()
        echo [format "  loaded %-22s at 0x%08X: %d KB in %.1f s" [file tail $f] $a \
            [expr {[file size $f] / 1024}] [expr {$ms / 1000.0}]]
    }
    targets zynq.cpu0
    cpu_clean
    reg pc 0x4000000
    resume
    echo "U-Boot proper started; it boots Linux from the script at 0x3000000"
}
