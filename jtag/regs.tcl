# OpenOCD procs for PL registers on M_AXI_GP0 (0x40000000) through the DAP's AHB-AP (target
# `ahb`, jtag/pynq-z1.cfg): no CPU involvement, ~1.4 ms per read. Run after ps7_init with the
# PL configured, then ps7_post_config (level shifters on, FPGA resets released).
# Adapted from audio-mechanic/pynq/jtag/logger.tcl (90e130a), where the held-access trap below
# was diagnosed on this board (docs/board/pynq-z1.md).

set PL_BASE 0x40000000

proc pl_rd {off} {
    global PL_BASE PL_OK; if {![info exists PL_OK]} { pl_check }
    return [lindex [ahb read_memory [expr {$PL_BASE + $off}] 32 1] 0]
}
proc pl_wr {off val} {
    global PL_BASE PL_OK; if {![info exists PL_OK]} { pl_check }
    ahb mww [expr {$PL_BASE + $off}] $val
}

# A bus access to the PL while its side of M_AXI_GP0 isn't live (level shifters off, PL held in
# reset or unconfigured, FCLK0 stopped) is HELD by the interconnect, not failed: the AHB-AP keeps
# CSW.TrInProg set and every new OpenOCD session fails to examine `ahb` ("JTAG-DP STICKY ERROR").
# ps7_post_config with the PL loaded releases it. Never use an SLCR soft reset (it takes down CPU
# debug until power-off).
proc ahb_usable {} { return [expr {![catch {ahb read_memory 0xF8000900 32 1}]}] }
proc pl_recover {} {
    if {[ahb_usable]} { return 1 }
    zynq.dap dpreg 4 0x50000032  ;# clear the DP's sticky flags, keep the power-up requests
    catch {ahb arp_examine}
    return [ahb_usable]
}
proc pl_check {} {
    global PL_OK
    catch {unset PL_OK}
    if {![pl_recover]} {
        error "pl_check: the AHB-AP is held by an earlier access to the PL (CSW.TrInProg). Run 'jtag/bringup.sh gate' (its ps7_post_config releases it). Don't use an SLCR soft reset."
    }
    set ls  [lindex [ahb read_memory 0xF8000900 32 1] 0]
    set rst [lindex [ahb read_memory 0xF8000240 32 1] 0]
    if {$ls != 0xF || ($rst & 1)} {
        error [format "pl_check: the PL side of M_AXI_GP0 isn't live (LVL_SHFTR_EN 0x%X, FPGA_RST_CTRL 0x%X): an access would be held and wedge the AHB-AP. Run 'jtag/bringup.sh gate' first (also after a power cycle)." $ls $rst]
    }
    set PL_OK 1
}

# PS/PL gate (rtl/ps7/ps7_regs.v): ID, scratch, FCLK0 frequency, inputs, LED walk.
proc gate_check {} {
    pl_check
    set ok 1
    set id [pl_rd 0x00]
    echo [format "ID       0x%08X %s" $id [expr {$id == 0x564D4952 ? "ok (VMIR)" : "WRONG"}]]
    if {$id != 0x564D4952} { echo "GATE FAIL (no response from the PL register block)"; return }
    echo [format "VERSION  0x%08X" [pl_rd 0x04]]
    foreach pat {0xDEADBEEF 0x12345678 0x00000000 0xFFFFFFFF} {
        pl_wr 0x08 $pat
        set got [pl_rd 0x08]
        if {$got != $pat} { echo [format "SCRATCH  wrote 0x%08X read 0x%08X" $pat $got]; set ok 0 }
    }
    echo "SCRATCH  [expr {$ok ? {ok} : {FAIL}}]"
    set t0 [clock milliseconds]; set c0 [pl_rd 0x10]
    sleep 5000
    set t1 [clock milliseconds]; set c1 [pl_rd 0x10]
    set mhz [expr {double(($c1 - $c0) & 0xFFFFFFFF) / ($t1 - $t0) / 1000.0}]
    echo [format "FCLK0    %.2f MHz (expect ~100)" $mhz]
    if {abs($mhz - 100.0) > 3.0} { set ok 0 }
    set in [pl_rd 0x14]
    echo [format "INPUTS   BTN=%d%d%d%d SW=%d%d" [expr {($in>>3)&1}] [expr {($in>>2)&1}] \
        [expr {($in>>1)&1}] [expr {$in&1}] [expr {($in>>5)&1}] [expr {($in>>4)&1}]]
    for {set i 0} {$i < 16} {incr i} { pl_wr 0x0C [expr {1 << ($i % 8)}]; sleep 200 }
    pl_wr 0x0C 0
    echo "GATE [expr {$ok ? {PASS} : {FAIL}}]"
}

# Bring-up status words of the mode A build (hdmi_rx_board STATUS_GP0: capture engine 0x58-0x64,
# rtl/hdmi/hdmi_gp0_status.v, docs/capture-interface.md). `hdmi_st 1` also clears the sticky
# error flag afterwards. Each word is read twice (bits are synchronised one by one).
proc hdmi_st {{clear 0}} {
    pl_check
    set C 0x03C00000
    if {[pl_rd $C] != 0x56434150} { echo "HDMI_ST: no capture engine (MAGIC)"; return }
    foreach {n o} {st 0x58 mode 0x5C total 0x60 khz 0x64} {
        set a [pl_rd [expr {$C + $o}]]; set b [pl_rd [expr {$C + $o}]]
        if {$a != $b} { set b [pl_rd [expr {$C + $o}]] }
        set v($n) $b
    }
    if {($v(st) >> 24) == 0} { echo "HDMI_ST: this design has no status words (reads 0)"; return }
    set s $v(st)
    echo [format "HDMI_ST 0x%08X  rx_mmcm=%d idelay=%d lanes=%d%d%d deskew=%d hdmi=%d sink_hpd=%d src_hpd=%d core_mmcm=%d" \
        $s [expr {($s>>1)&1}] [expr {($s>>2)&1}] [expr {($s>>10)&1}] [expr {($s>>9)&1}] [expr {($s>>8)&1}] \
        [expr {($s>>3)&1}] [expr {($s>>4)&1}] [expr {($s>>5)&1}] [expr {($s>>6)&1}] [expr {($s>>18)&1}]]
    echo [format "        class=%d (valid %d) drp_error=%d err_last_second=%d err_sticky=%d" \
        [expr {($s>>13)&3}] [expr {$s&1}] [expr {($s>>15)&1}] [expr {($s>>16)&1}] [expr {($s>>17)&1}]]
    echo [format "        mode %dx%d%s (total %dx%d, hpol %d vpol %d), TMDS clock %d kHz" \
        [expr {$v(mode)&0x1FFF}] [expr {($v(mode)>>16)&0xFFF}] [expr {($s>>7)&1 ? "i" : "p"}] \
        [expr {$v(total)&0x1FFF}] [expr {($v(total)>>16)&0xFFF}] [expr {($s>>12)&1}] [expr {($s>>11)&1}] \
        [expr {$v(khz)&0x3FFFF}]]
    if {$clear} { pl_wr [expr {$C + 0x58}] 0; echo "        err_sticky cleared" }
}
