# OpenOCD procs: the S_AXI_HP0 probe (rtl/ps7/top/ps7_hp0_probe_top.v, Phase 5 F1) over JTAG.
# Needs ps7_init.tcl and regs.tcl (the `ahb` target, pl_rd/pl_wr/pl_check). Run by
# `jtag/bringup.sh hp0` after ps7_init WITH DDR, the bitstream load and ps7_post_config.
# Everything goes through the DAP's AHB-AP: GP0 registers at 0x4xxxxxxx and DDR (bypassing
# the CPU caches; CPU0 stays halted). Prints one PASS/FAIL line per test and an overall
# "HP0 PROBE PASS/FAIL".
#
# GP0 map: 0x40000000 Gate A (ps7_regs), 0x43C00000 capture engine (cap_audio,
# sw/pump/capture_regs.h), 0x43C01000 hp0_probe (rtl/ps7/hp0_probe.v).

set HP0_P 0x03C01000            ;# probe registers, offset from PL_BASE (0x40000000)
set HP0_C 0x03C00000            ;# capture engine registers
set HP0_OK 1

proc p_rd {o} { global HP0_P; return [pl_rd [expr {$HP0_P + $o}]] }
proc p_wr {o v} { global HP0_P; pl_wr [expr {$HP0_P + $o}] $v }
proc c_rd {o} { global HP0_C; return [pl_rd [expr {$HP0_C + $o}]] }
proc c_wr {o v} { global HP0_C; pl_wr [expr {$HP0_C + $o}] $v }
proc ddr_rd {a n} { return [ahb read_memory $a 32 $n] }
proc ddr_fill {a n v} {
    set l {}
    for {set i 0} {$i < $n} {incr i} { lappend l $v }
    ahb write_memory $a 32 $l
}
proc hp0_fail {msg} { global HP0_OK; set HP0_OK 0; echo "  FAIL: $msg" }
proc hex {v} { return [format "0x%08X" [expr {$v & 0xFFFFFFFF}]] }

# PS-side state relevant to HP0 (read-only)
proc hp0_ps_state {} {
    echo [format "SLCR LVL_SHFTR_EN %s  FPGA_RST_CTRL %s  FPGA0_CLK_CTRL %s" \
        [hex [ps7_rd 0xF8000900]] [hex [ps7_rd 0xF8000240]] [hex [ps7_rd 0xF8000170]]]
    echo [format "DDRC operating_mode %d  arb wr port pri 0-3: %s %s %s %s" \
        [expr {[ps7_rd 0xF8006054] & 7}] [hex [ps7_rd 0xF8006208]] [hex [ps7_rd 0xF800620C]] \
        [hex [ps7_rd 0xF8006210]] [hex [ps7_rd 0xF8006214]]]
    echo [format "AFI0 RDCHAN_CTRL %s WRCHAN_CTRL %s WRCHAN_ISSUINGCAP %s WRQOS %s WRDATAFIFO_LEVEL %s" \
        [hex [ps7_rd 0xF8008000]] [hex [ps7_rd 0xF8008014]] [hex [ps7_rd 0xF8008018]] \
        [hex [ps7_rd 0xF800801C]] [hex [ps7_rd 0xF8008020]]]
    echo [format "TZ_DDR_RAM %s  SECURITY2..: DDR_URGENT %s" [hex [ps7_rd 0xF8000430]] [hex [ps7_rd 0xF8000600]]]
}

# One pattern run: COUNT bursts of LEN+1 beats from ADDR; checks STATUS, B responses, the DDR
# contents (beat at A: lo = A ^ seed, hi = ~(A ^ seed)) and GUARD words after the end
# untouched. ctrl_extra: AWCACHE/AWPROT bits of CTRL ([7:4], [10:8]).
proc hp0_pattern {name addr count len seed {cache 3} {prot 0} {check_words -1}} {
    set beats [expr {$count * ($len + 1)}]
    set words [expr {$beats * 2}]
    if {$check_words < 0} { set check_words $words }
    set guard 16
    ddr_fill $addr [expr {$check_words + $guard}] 0xDEADBEEF
    if {$check_words < $words} {
        ddr_fill [expr {$addr + 4 * $words}] $guard 0xDEADBEEF
    }
    p_wr 0x08 $addr; p_wr 0x0C $count; p_wr 0x10 $seed
    p_wr 0x04 [expr {($len << 12) | ($prot << 8) | ($cache << 4)}]
    p_wr 0x04 [expr {($len << 12) | ($prot << 8) | ($cache << 4) | 1}]
    set t0 [clock milliseconds]
    while 1 {
        set st [p_rd 0x14]
        if {!($st & 1)} break
        if {[clock milliseconds] - $t0 > 3000} { break }
        sleep 10
    }
    set cyc [p_rd 0x18]; set ok [p_rd 0x1C]; set bad [p_rd 0x20]
    set info [format "%s: %d bursts x %d beats @%s cache %X prot %d: STATUS %s, %d OKAY, %d err, %d clocks" \
        $name $count [expr {$len + 1}] [hex $addr] $cache $prot [hex $st] $ok $bad $cyc]
    if {$cyc > 0} {
        append info [format " (%.0f MB/s)" [expr {$beats * 8.0 * 100.0 / $cyc}]]
    }
    append info [format ", AW stalls %d, W stalls %d" [p_rd 0x3C] [p_rd 0x38]]
    echo "  $info"
    set fails 0
    if {$st & 1} { hp0_fail "$name: still busy after 3 s (no B responses: HP0 not live?) AFI [hex [p_rd 0x24]]"; return 0 }
    if {!($st & 2) || ($st & 4) || $ok != $count} {
        hp0_fail [format "%s: done %d err %d first BRESP %d" $name [expr {($st >> 1) & 1}] [expr {($st >> 2) & 1}] [expr {($st >> 4) & 3}]]
        incr fails
    }
    set got [ddr_rd $addr $check_words]
    set nbad 0
    for {set i 0} {$i < $check_words} {incr i 2} {
        set a [expr {$addr + 4 * $i}]
        set lo [expr {($a ^ $seed) & 0xFFFFFFFF}]
        set hi [expr {~$lo & 0xFFFFFFFF}]
        set glo [lindex $got $i]; set ghi [lindex $got [expr {$i + 1}]]
        if {$glo != $lo || $ghi != $hi} {
            if {$nbad < 8} {
                echo [format "    @%s want %s_%s got %s_%s" [hex $a] [hex $hi] [hex $lo] [hex $ghi] [hex $glo]]
            }
            incr nbad
        }
    }
    set gw [ddr_rd [expr {$addr + 4 * $words}] $guard]
    set gbad 0
    foreach g $gw { if {$g != 0xDEADBEEF} { incr gbad } }
    if {$nbad || $gbad} {
        hp0_fail "$name: $nbad of [expr {$check_words / 2}] beats wrong, $gbad guard words overwritten"
        incr fails
    }
    if {!$fails} { echo "  PASS $name ([expr {$check_words / 2}] beats checked)" }
    return [expr {!$fails}]
}

# A run that must be rejected: every B response DECERR (3), no beat written, guard intact.
proc hp0_expect_decerr {name addr count len seed cache prot} {
    set words [expr {$count * ($len + 1) * 2}]
    ddr_fill $addr [expr {$words + 16}] 0xDEADBEEF
    p_wr 0x08 $addr; p_wr 0x0C $count; p_wr 0x10 $seed
    p_wr 0x04 [expr {($len << 12) | ($prot << 8) | ($cache << 4)}]
    p_wr 0x04 [expr {($len << 12) | ($prot << 8) | ($cache << 4) | 1}]
    set t0 [clock milliseconds]
    while {([p_rd 0x14] & 1) && [clock milliseconds] - $t0 < 3000} { sleep 10 }
    set st [p_rd 0x14]; set ok [p_rd 0x1C]; set bad [p_rd 0x20]
    set nw 0
    foreach g [ddr_rd $addr [expr {$words + 16}]] { if {$g != 0xDEADBEEF} { incr nw } }
    echo [format "  %s: STATUS %s, %d OKAY, %d err, first BRESP %d, %d words changed" $name [hex $st] $ok $bad \
        [expr {($st >> 4) & 3}] $nw]
    if {($st & 1) || $ok != 0 || $bad != $count || (($st >> 4) & 3) != 3 || $nw != 0} {
        hp0_fail "$name: not a clean DECERR rejection"
        return 0
    }
    echo "  PASS $name"
    return 1
}

# Capture engine with the synthetic audio source. Checks entries (offset chain, length,
# header seq/PTS/flags, dropped counts) and every word of the blocks in DDR (samples:
# L = running count, R = ~L, consecutive within and across delivered blocks of a gap-free
# source modulo dropped blocks).
proc cap_check_entries {name base size nmax blk pts_step} {
    # (the last entry may be short: the engine closes the open block at disable)
    set rd [c_rd 0x18]
    set n 0; set fails 0
    set prev_seq -1; set prev_pts -1; set prev_last -1
    while {$n < $nmax} {
        set st [c_rd 0x0C]
        if {($st >> 16) == 0} break
        set off [c_rd 0x20]; set info [c_rd 0x24]; set lo [c_rd 0x28]; set hi [c_rd 0x2C]
        c_wr 0x30 1
        set len [expr {$info & 0xFFFF}]; set drop [expr {($info >> 16) & 0xFF}]
        set disc [expr {($info >> 24) & 1}]; set err [expr {($info >> 25) & 1}]
        set seq [expr {($hi >> 24) & 0x7F}]
        set pts [expr {(($hi & 1) << 32) | $lo}]
        set e ""
        if {!($info >> 31)} { append e " not-valid" }
        if {$off != ($rd & ($size - 1))} { append e [format " offset %s want %s" [hex $off] [hex [expr {$rd & ($size - 1)}]]] }
        set last [expr {([c_rd 0x0C] >> 16) == 0}]
        if {$len != $blk + 1 && !($last && $len >= 1 && $len < $blk + 1)} { append e " len $len" }
        if {$err} { append e " write-error" }
        if {!($hi >> 31)} { append e " not-a-header" }
        if {$prev_seq >= 0} {
            set skipped [expr {($seq - $prev_seq - 1) & 0x7F}]
            if {$drop != ($skipped > 255 ? 255 : $skipped) && $drop < 127} { append e " drop $drop seq-gap $skipped" }
            if {$disc != ($drop > 0)} { append e " disc $disc drop $drop" }
            if {(($pts - $prev_pts) & 0x1FFFFFFFF) != (($drop + 1) * $pts_step) && $drop < 127} {
                append e " pts step [expr {$pts - $prev_pts}]"
            }
        }
        # block data: read it from the ring (wrapping)
        set words {}
        set o $off
        set left [expr {2 * $len}]
        while {$left > 0} {
            set chunk [expr {($size - $o) / 4}]
            if {$chunk > $left} { set chunk $left }
            set words [concat $words [ddr_rd [expr {$base + $o}] $chunk]]
            set left [expr {$left - $chunk}]
            set o [expr {($o + 4 * $chunk) & ($size - 1)}]
        }
        if {[lindex $words 0] != $lo || [lindex $words 1] != $hi} { append e " ring header differs from index" }
        set nb 0
        for {set k 1} {$k < $len} {incr k} {
            set wl [lindex $words [expr {2 * $k}]]; set wh [lindex $words [expr {2 * $k + 1}]]
            set l [expr {$wl & 0xFFFFFF}]
            set r [expr {(($wh & 0xFFFF) << 8) | ($wl >> 24)}]
            set ok [expr {$r == (~$l & 0xFFFFFF) && ($wh >> 16) == 0}]
            if {$k > 1} {
                if {$l != (($prev_l + 1) & 0xFFFFFF)} { set ok 0 }
            } elseif {$prev_last >= 0 && $drop < 127} {
                if {$l != (($prev_last + 1 + $drop * $blk) & 0xFFFFFF)} { set ok 0 }
            }
            if {!$ok} { incr nb }
            set prev_l $l
        }
        if {$nb} { append e " $nb bad samples" }
        if {$len > 1} { set prev_last $prev_l }
        if {$e ne ""} {
            incr fails
            if {$fails <= 8} { echo [format "    entry %d @%s seq %d:%s" $n [hex $off] $seq $e] }
        }
        set rd [expr {($rd + 8 * $len) & 0xFFFFFFFF}]
        c_wr 0x18 $rd
        set prev_seq $seq; set prev_pts $pts
        incr n
    }
    if {$fails} { hp0_fail "$name: $fails of $n entries wrong" } else { echo "  PASS $name: $n entries, all words exact" }
    return $n
}

proc cap_stats {} {
    return [format "STATUS %s WR_PTR %s RD_PTR %s FILL %d blocks %d drop_ring %d drop_idx %d skip %d axi_err %d in %d; src words %d stalls %d" \
        [hex [c_rd 0x0C]] [hex [c_rd 0x1C]] [hex [c_rd 0x18]] [c_rd 0x48] [c_rd 0x40] [c_rd 0x34] \
        [c_rd 0x38] [c_rd 0x3C] [c_rd 0x44] [c_rd 0x4C] [p_rd 0x30] [p_rd 0x34]]
}

proc cap_reset {base size} {
    c_wr 0x08 0
    c_wr 0x10 $base; c_wr 0x14 $size
    c_wr 0x08 0x100
    sleep 10
    if {[c_rd 0x0C] & 2} { hp0_fail "capture: soft reset stuck busy"; return 0 }
    c_wr 0x08 0x3                   ;# enable + IRQ enable
    return 1
}

proc cap_test {} {
    p_wr 0x04 0x32                  ;# HP0 to the capture engine (sel_cap), cache 3, source off
    # 1) real-time rate (48 kHz words, 192-sample blocks) for 1 s into a 1 MiB ring (holds
    # ~670 blocks, the index 512): nothing may be dropped; the PS side (this script) reads
    # everything afterwards
    if {![cap_reset 0x0A100000 0x100000]} return
    # TS_RATE 2083: FCLK0 = 100 MHz under ps7_init alone; the pump runs FCLK0 at 90.91 MHz -> 1894
    p_wr 0x28 2083; p_wr 0x2C [expr {(360 << 16) | 192}]
    p_wr 0x04 0x36                  ;# source on
    sleep 1000
    p_wr 0x04 0x32                  ;# source off (mid-block)
    sleep 5
    c_wr 0x08 0                     ;# disable: the open block is closed (short last entry)
    sleep 5
    echo "  capture 48k: [cap_stats]"
    set ne [expr {[c_rd 0x0C] >> 16}]
    if {$ne < 240 || $ne > 262} { hp0_fail "capture 48k: $ne index entries after 1 s (expect ~250)" }
    if {[c_rd 0x34] || [c_rd 0x38] || [c_rd 0x44] || [p_rd 0x34]} {
        hp0_fail "capture 48k: drops/errors/stalls (drop_ring [c_rd 0x34] drop_idx [c_rd 0x38] axi_err [c_rd 0x44] src stalls [p_rd 0x34])"
    }
    cap_check_entries "capture 48k" 0x0A100000 0x100000 1000 192 360
    # 2) full speed (one word per clock offered: 800 MB/s) into a 64 KiB ring that nobody
    # releases: it fills (~41 blocks), then whole blocks are dropped and counted
    if {![cap_reset 0x0A100000 0x10000]} return
    p_wr 0x28 1
    p_wr 0x04 0x36; sleep 100; p_wr 0x04 0x32
    sleep 5; c_wr 0x08 0; sleep 5
    echo "  capture fast: [cap_stats]"
    set dr [c_rd 0x34]
    if {$dr == 0} { hp0_fail "capture fast: no blocks dropped with the ring full" }
    if {[c_rd 0x44]} { hp0_fail "capture fast: AXI errors [c_rd 0x44]" }
    cap_check_entries "capture fast (first fill)" 0x0A100000 0x10000 1000 192 360
    # 3) ring released by the checks above: refill; the first entry carries the drops
    c_wr 0x08 0x3
    p_wr 0x04 0x36; sleep 50; p_wr 0x04 0x32
    sleep 5; c_wr 0x08 0; sleep 5
    set info [c_rd 0x24]
    echo [format "  capture refill: head INFO %s (disc %d, dropped %d); %s" [hex $info] \
        [expr {($info >> 24) & 1}] [expr {($info >> 16) & 0xFF}] [cap_stats]]
    if {!(($info >> 24) & 1) || (($info >> 16) & 0xFF) == 0} {
        hp0_fail "capture refill: entry after drops not flagged (disc + dropped count)"
    }
    cap_check_entries "capture refill" 0x0A100000 0x10000 1000 192 360
    if {[c_rd 0x44]} { hp0_fail "capture: AXI errors [c_rd 0x44]" }
    p_wr 0x04 0x30                  ;# HP0 back to the probe
}

proc hp0_run {} {
    global HP0_OK
    set HP0_OK 1
    pl_check
    set id [pl_rd 0x00]
    echo [format "Gate A ID %s VERSION %s" [hex $id] [hex [pl_rd 0x04]]]
    if {$id != 0x564D4952} { echo "HP0 PROBE FAIL (no PL register block)"; return }
    set pm [p_rd 0x00]; set cm [c_rd 0x00]
    echo [format "probe magic %s (want 0x48503050), capture magic %s (want 0x56434150) version %s" \
        [hex $pm] [hex $cm] [hex [c_rd 0x04]]]
    if {$pm != 0x48503050 || $cm != 0x56434150} { echo "HP0 PROBE FAIL (wrong design)"; return }
    set t0 [clock milliseconds]; set f0 [pl_rd 0x10]; sleep 1000
    set mhz [expr {double(([pl_rd 0x10] - $f0) & 0xFFFFFFFF) / ([clock milliseconds] - $t0) / 1000.0}]
    echo [format "FCLK0 %.2f MHz" $mhz]
    hp0_ps_state
    p_wr 0x04 0x30                  ;# HP0 to the probe, cache 3, prot 0
    # T1: one single-beat write
    hp0_pattern "T1 single beat" 0x0A000000 1 0 0x11110000
    # T2: 16-beat bursts, 8 KiB
    hp0_pattern "T2 16-beat bursts" 0x0A001000 64 15 0x22220000
    # T3: 4-beat bursts at a 32-byte aligned odd address, and 1-beat runs
    hp0_pattern "T3 4-beat bursts" 0x0A003020 37 3 0x33330000
    hp0_pattern "T4 1-beat x 100" 0x0A004008 100 0 0x44440000
    # T5: AWCACHE 0 (device, non-bufferable) and AWPROT non-secure
    hp0_pattern "T5 cache 0" 0x0A005000 16 15 0x55550000 0 0
    # T6: non-secure writes. TZ_DDR_RAM = 0 (ps7_init leaves all DDR secure), so the DDRC
    # must reject them: every burst DECERR, DDR untouched (board, 2026-12-11: exactly so)
    hp0_expect_decerr "T6 prot non-secure (expect DECERR)" 0x0A006000 16 15 0x66660000 3 2
    # T7: 1 MiB at full speed (throughput); the first 8 KiB, the last beat and the guard checked
    hp0_pattern "T7 1 MiB throughput" 0x0A200000 8192 15 0x77770000 3 0 2048
    set got [ddr_rd 0x0A2FFFF8 2]
    set a 0x0A2FFFF8
    set lo [expr {($a ^ 0x77770000) & 0xFFFFFFFF}]
    if {[lindex $got 0] != $lo || [lindex $got 1] != (~$lo & 0xFFFFFFFF)} {
        hp0_fail "T7: last beat [hex [lindex $got 1]]_[hex [lindex $got 0]]"
    } else { echo "  PASS T7 last beat" }
    # capture engine + synthetic audio
    cap_test
    echo [expr {$HP0_OK ? "HP0 PROBE PASS" : "HP0 PROBE FAIL"}]
}
