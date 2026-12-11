# OpenOCD procs for the DDR bring-up over JTAG (docs/board/pynq-z1.md, "DDR"). Needs ps7_init.tcl and
# regs.tcl (for the `ahb` target). CPU0 runs sw/memtest/memtest.c from OCM; the host loads it
# and polls its result block through the AHB-AP while it runs.

set MT_LOAD   0xFFFF0000
set MT_RESULT 0xFFFFC000
set MT_NAMES {databus addrbus lanes addr ~addr checker ~checker random1 random2 unused}
# struct result (memtest.c): magic 0, test 4, addr 8, passes 12, want_passes 16, errors[10] 20,
# first_addr[10] 60, first_want[10] 100, first_got[10] 140, ocm_cfg 180, scu_filter_start 184

proc mt_rd {off} { global MT_RESULT; return [lindex [ahb read_memory [expr {$MT_RESULT + $off}] 32 1] 0] }

# DDR up: fence the PL, ps7_init with DDR, then post_config (PL usable again) and a check.
proc ddr_init {} {
    targets zynq.cpu0
    halt
    ps7_pre_config
    ps7_init 0
    ps7_post_config
    set m [expr {[ps7_rd 0xF8006054] & 7}]
    echo [format "DDRC operating_mode %d (1 = normal)" $m]
    if {$m != 1} { error "DDR controller not in normal mode" }
}

# Load memtest.bin into OCM, run it for PASSES full passes, poll, and print the results.
proc ddr_memtest {bin {passes 1} {timeout_s 1800}} {
    global MT_LOAD MT_NAMES
    targets zynq.cpu0
    halt
    targets ahb
    load_image $bin $MT_LOAD bin
    ahb mww [expr {0xFFFFC000 + 16}] $passes   ;# want_passes
    ahb mww 0xFFFFC000 0                       ;# magic
    targets zynq.cpu0
    reg cpsr 0x1D3
    reg pc $MT_LOAD
    resume
    set t0 [clock seconds]
    set last -1
    while 1 {
        sleep 2000
        set magic [mt_rd 0]; set test [mt_rd 4]; set addr [mt_rd 8]; set done [mt_rd 12]
        if {$magic == 0x4D454D44} break
        if {$test != $last || ([clock seconds] - $t0) % 30 < 2} {
            set name [expr {$test < 10 ? [lindex $MT_NAMES $test] : "?"}]
            echo [format "  %4ds pass %d test %d (%s) at 0x%08X" [expr {[clock seconds] - $t0}] \
                [expr {$done + 1}] $test $name $addr]
            set last $test
        }
        if {[clock seconds] - $t0 > $timeout_s} { echo "memtest: timeout"; break }
    }
    set secs [expr {[clock seconds] - $t0}]
    targets zynq.cpu0
    halt
    echo [format "memtest: %d of %d passes in %d s (OCM_CFG 0x%X, SCU filter start 0x%X)" \
        [mt_rd 12] $passes $secs [mt_rd 180] [mt_rd 184]]
    set total 0
    for {set t 0} {$t < 10} {incr t} {
        set e [mt_rd [expr {20 + 4 * $t}]]
        incr total $e
        set line [format "  %-9s errors %d" [lindex $MT_NAMES $t] $e]
        if {$e} {
            append line [format "  first at 0x%08X want 0x%08X got 0x%08X" \
                [mt_rd [expr {60 + 4 * $t}]] [mt_rd [expr {100 + 4 * $t}]] [mt_rd [expr {140 + 4 * $t}]]]
        }
        echo $line
    }
    echo [expr {$total == 0 && [mt_rd 0] == 0x4D454D44 ? "MEMTEST PASS" : "MEMTEST FAIL"}]
}
