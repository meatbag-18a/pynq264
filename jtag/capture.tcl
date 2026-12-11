# OpenOCD procs: Phase 5 capture top (rtl/hdmi/top/hdmi_capture_top.v) on the board without
# software: enable the capture engine, let it record the HDMI audio for SECS seconds into a
# 16 MiB DDR ring, then read every index entry (and pop it) and the ring contents over the
# AHB-AP, printed as tagged lines (IDX ..., RING ...) that jtag/capture_wav.py parses from the
# OpenOCD log (checks + WAV). Needs ps7_init.tcl and
# regs.tcl. Run by `jtag/bringup.sh capture [SECS] [OUT]` after ps7_init with DDR, the
# bitstream and ps7_post_config. The index holds 512 blocks (2.0 s at 48 kHz) and is only
# read afterwards, so SECS is at most 2.

set CAP_R 0x03C00000            ;# capture engine registers, offset from PL_BASE

proc cr {o} { global CAP_R; return [pl_rd [expr {$CAP_R + $o}]] }
proc cw {o v} { global CAP_R; pl_wr [expr {$CAP_R + $o}] $v }
proc h8 {v} { return [format "%08X" [expr {$v & 0xFFFFFFFF}]] }

proc cap_stats {} {
    return [format "STATUS 0x%s WR_PTR 0x%s RD_PTR 0x%s FILL %d blocks %d drop_ring %d drop_idx %d skip %d axi_err %d in_words %d" \
        [h8 [cr 0x0C]] [h8 [cr 0x1C]] [h8 [cr 0x18]] [cr 0x48] [cr 0x40] [cr 0x34] [cr 0x38] [cr 0x3C] \
        [cr 0x44] [cr 0x4C]]
}

proc cap_run {secs {base 0x0A000000} {size 0x01000000}} {
    pl_check
    set id [pl_rd 0x00]; set m [cr 0x00]
    echo [format "Gate A ID 0x%s VERSION 0x%s, capture MAGIC 0x%s VERSION 0x%s" [h8 $id] [h8 [pl_rd 0x04]] [h8 $m] [h8 [cr 0x04]]]
    if {$id != 0x564D4952 || $m != 0x56434150} { echo "CAPTURE FAIL (wrong design)"; return }
    # PTS now (0x50 latches bit 32 for 0x54): 1 s apart -> ~90000 ticks
    set p0 [cr 0x50]; set h0 [cr 0x54]; set t0 [clock milliseconds]
    sleep 1000
    set p1 [cr 0x50]; set h1 [cr 0x54]; set dt [expr {[clock milliseconds] - $t0}]
    set dp [expr {((($h1 << 32) | $p1) - (($h0 << 32) | $p0)) & 0x1FFFFFFFF}]
    echo [format "PTS now %d -> %d: %d ticks in %d ms (%.0f Hz; expect ~90000)" $p0 $p1 $dp $dt \
        [expr {$dp * 1000.0 / $dt}]]
    echo "PTSNOW $dp $dt"
    if {$secs > 2.0} { set secs 2.0; echo "SECS limited to 2 (index depth 512 blocks)" }
    cw 0x08 0
    cw 0x10 $base; cw 0x14 $size
    # wait for audio: the engine discards the stream while disabled, IN_WORDS counts it
    # (the design drops the source HPD for 1 s after configuration; the source then
    # re-reads the EDID and restarts audio)
    set t0 [clock milliseconds]
    set w0 [cr 0x4C]
    set audio 0
    while {[clock milliseconds] - $t0 < 30000} {
        sleep 500
        set w1 [cr 0x4C]
        if {(($w1 - $w0) & 0xFFFFFFFF) > 5000} { set audio 1; break }
        set w0 $w1
    }
    if {!$audio} { echo "CAPTURE FAIL: no audio words from the HDMI decoder within 30 s ([cap_stats])"; return }
    echo [format "audio present after %.1f s" [expr {([clock milliseconds] - $t0) / 1000.0}]]
    sleep 1000
    cw 0x08 0x100
    sleep 10
    if {[cr 0x0C] & 2} { echo "CAPTURE FAIL: soft reset stuck"; return }
    cw 0x08 1
    set t1 [clock milliseconds]
    sleep [expr {int($secs * 1000)}]
    cw 0x08 0
    set ms [expr {[clock milliseconds] - $t1}]
    sleep 20
    echo "after ${ms} ms: [cap_stats]"
    # index entries
    echo "CFG [h8 $base] [h8 $size] $ms"
    set n 0
    while {([cr 0x0C] >> 16) > 0} {
        set off [cr 0x20]; set info [cr 0x24]; set lo [cr 0x28]; set hi [cr 0x2C]
        cw 0x30 1
        echo "IDX [h8 $off] [h8 $info] [h8 $hi] [h8 $lo]"
        incr n
    }
    # ring contents up to WR_PTR (no wrap: 16 MiB >> 2 s of audio)
    set wr [cr 0x1C]
    set words [expr {$wr / 4}]
    for {set i 0} {$i < $words} {incr i 4096} {
        set k [expr {$words - $i < 4096 ? $words - $i : 4096}]
        set l [ahb read_memory [expr {$base + 4 * $i}] 32 $k]
        set line {}
        foreach w $l { lappend line [h8 $w] }
        echo "RING [h8 [expr {4 * $i}]] [join $line { }]"
    }
    echo "read $n index entries and $wr ring bytes"
    echo "final: [cap_stats]"
}
