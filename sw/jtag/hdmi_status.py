#!/usr/bin/env python3
"""Read (and poke) the HDMI designs' status register over JTAG.

The Phase 2/3 bitstreams (rtl/hdmi/top/hdmi_rx_board.v) put a 576-bit
register on BSCANE2 USER1. This script runs OpenOCD with pynq_z1.cfg,
scans IR=USER1 (0x02) and a 576-bit DR, and decodes the fields. No Linux,
no PS software. The board's USB/JTAG port must be attached and the
bitstream loaded (openFPGALoader -c digilent <file>.bit).

    sw/jtag/hdmi_status.py               # one reading
    sw/jtag/hdmi_status.py --watch 5     # every 5 s
    sw/jtag/hdmi_status.py --clear       # clear the error counters
    sw/jtag/hdmi_status.py --rescan      # re-run the eye scan on all lanes
    sw/jtag/hdmi_status.py --hpd         # drop source HPD for 200 ms
    sw/jtag/hdmi_status.py --edid-rescan # EDID proxy: re-read the monitor's EDID
    sw/jtag/hdmi_status.py --json        # machine-readable

Drop-out diagnostics (docs/phases/03-dropout-survey.md §7; rtl/hdmi/hdmi_diag.v) on
BSCANE2 USER3 (IR 0x22), in every hdmi_rx_board top including mode A:

    sw/jtag/hdmi_status.py --diag                 # diagnostics only (also for mode A)
    sw/jtag/hdmi_status.py --diag-clear           # clear the sticky diagnostic counters
    sw/jtag/hdmi_status.py --modes hpdq=1,lockf=1,txsplit=1,txresync=0   # fix mode bits
With a USER1 design, readings (and --json) include the diagnostics as diag_* fields.

Phase 4 bitstream (design 4, hdmi_passthrough_top with hdmi_audio): a
second register on BSCANE2 USER2 (IR 0x03) carries the audio status and
reads the capture RAM (rtl/hdmi/aud_jtag.v; field map in audcap.py):

    sw/jtag/hdmi_status.py --audio                  # audio status only
    sw/jtag/hdmi_status.py --capture cap1           # capture -> cap1.wav, cap1.bin, cap1.txt
    sw/jtag/hdmi_status.py --capture cap1 --ref test48k.wav   # + bit-exact comparison
    sw/jtag/hdmi_status.py --aclear                 # clear decoder/FIFO counters
    sw/jtag/hdmi_status.py --hold / --release       # stop/restart draining the FIFO (overflow test)
    sw/jtag/hdmi_status.py --flush                  # empty the FIFO

The audio status is a snapshot taken on request (a SNAP scan, then a read
scan in the same OpenOCD run), so its fields are never torn.

Multi-bit fields from the recovered-clock domain are snapshots refreshed
about every 7 ms and captured asynchronously, so a reading is taken twice
and repeated until two agree.
"""
import argparse
import json
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import audcap  # noqa: E402

CFG = Path(__file__).resolve().parent / "pynq_z1.cfg"
W = 576

# name: (lsb, width)   -- must match the assign to `status` in hdmi_rx_board.v
FIELDS = {
    "magic": (0, 32), "design": (32, 8),
    "rx_class_valid": (40, 1), "rx_mmcm_locked": (41, 1), "idelayctrl_rdy": (42, 1), "deskew_locked": (43, 1),
    "hdmi_mode": (44, 1), "sink_hpd_pin": (45, 1), "source_hpd_out": (46, 1), "interlaced": (47, 1),
    "lane_locked": (48, 3), "v_pol": (51, 1), "h_pol": (52, 1), "rx_class": (53, 2), "drp_error": (55, 1),
    "edid_reads": (56, 8), "rx_clock_khz": (64, 32),
    "eye_len0": (96, 5), "eye_len1": (101, 5), "eye_len2": (106, 5),
    "eye_start0": (112, 5), "eye_start1": (117, 5), "eye_start2": (122, 5),
    "offset0": (128, 4), "offset1": (132, 4), "offset2": (136, 4),
    "scans0": (144, 8), "scans1": (152, 8), "scans2": (160, 8),
    "deskew_d0": (168, 3), "deskew_d1": (171, 3), "deskew_d2": (174, 3), "deskew_relocks": (184, 8),
    "err_invalid0": (192, 32), "err_invalid1": (224, 32), "err_invalid2": (256, 32),
    "err_disp0": (288, 32), "err_disp1": (320, 32), "err_disp2": (352, 32),
    "h_total": (384, 13), "h_active": (400, 13), "v_total": (416, 12), "v_active": (432, 12),
    "frames": (448, 16), "islands_per_frame": (464, 16), "frame_crc": (480, 32),
    "mmcm_reprograms": (512, 8), "mmcm_relocks": (520, 8),
    # TX clean-up PLL (hdmi_rx_board TX_CLEAN = 1; 0 in builds without it)
    "tx_pll_relocks": (528, 8), "tx_cdc_slips": (536, 6), "tx_ok": (542, 1), "tx_pll_locked": (543, 1),
    "edid_proxy": (544, 32),     # edid_proxy status (0 in bitstreams without the proxy)
}
# USER3 drop-out diagnostics: must match rtl/hdmi/hdmi_diag.v (field map in its header)
W_DIAG, IR_DIAG, DIAG_MAGIC = 320, 0x22, 0xD1A6
DIAG_FIELDS = {
    "magic": (0, 16), "version": (16, 8), "modes": (24, 4), "modes_cfg": (28, 4),
    "uptime_s": (32, 24), "hpd_qual_ms": (56, 8),
    "hpd_edges": (64, 12), "hpd_min_pulse": (76, 16), "hpd_qual_changes": (92, 8),
    "drop_sink": (100, 8), "drop_kick": (108, 8), "drop_replug": (116, 8),
    "blanks": (124, 12), "blank_max": (136, 16), "lane_unlocks": (152, 8),
    "lock_lows": (160, 12), "lock_low_max": (172, 16),
    "rx_resets": (188, 8), "tx_resets": (196, 8), "clk_losses": (204, 8),
    "btn0": (212, 6), "btn2": (218, 6),
    "t_hpd": (224, 16), "t_blank": (240, 16), "t_lock": (256, 16), "t_drop": (272, 16),
    "t_rx_reset": (288, 16), "resyncs": (304, 8),
}
# version 2 ("lite", DIAG = 2: 128 bits, read through the same 320-bit scan; bits above 127 read 0)
W_DIAG_LITE = 128
DIAG_FIELDS_LITE = {
    "magic": (0, 16), "version": (16, 8), "modes": (24, 4), "modes_cfg": (28, 4),
    "uptime_s": (32, 16),
    "tx_resets": (48, 8), "rx_resets": (56, 8), "blanks": (64, 8), "lock_lows": (72, 8),
    "lane_unlocks": (80, 8), "hpd_qual_changes": (88, 8), "drop_sink": (96, 8),
    "txc_relocks": (104, 8), "txc_slips": (112, 6), "txc_ok": (118, 1), "txc_pll_locked": (119, 1),
}
MODE_BITS = {"hpdq": 0, "lockf": 1, "txsplit": 2, "txresync": 3}
TICK_US = 16


def diag_decode(x):
    fields = DIAG_FIELDS_LITE if (x >> 16) & 0xff == 2 else DIAG_FIELDS
    return {k: (x >> lsb) & ((1 << w) - 1) for k, (lsb, w) in fields.items()}


def read_diag():
    """USER3 read twice until two agree (counters in sysclk, captured asynchronously);
    None if no hdmi_diag is present."""
    a = scan(0, IR_DIAG, W_DIAG)
    for _ in range(5):
        b = scan(0, IR_DIAG, W_DIAG)
        if a == b:
            break
        a = b
    d = diag_decode(a)
    return d if d["magic"] == DIAG_MAGIC else None


def modes_text(m):
    return " ".join(f"{k}={m >> b & 1}" for k, b in MODE_BITS.items())


def show_diag(d):
    if d.get("version") == 2:
        print(f"diag (lite): modes {modes_text(d['modes'])} (at configuration {modes_text(d['modes_cfg'])})"
              f"   uptime {d['uptime_s']} s")
        print(f"  TX:        resets {d['tx_resets']};  clean-up clock: PLL locked {d['txc_pll_locked']},"
              f" running {d['txc_ok']}, relocks {d['txc_relocks']}, buffer slips {d['txc_slips']}")
        print(f"  RX:        resets {d['rx_resets']}, MMCM LOCKED lows {d['lock_lows']},"
              f" repeater blanks {d['blanks']}, lane unlocks {d['lane_unlocks']}")
        print(f"  HPD:       sink qualified changes {d['hpd_qual_changes']}, source drops by sink {d['drop_sink']}")
        return
    def t(x):
        return "none" if x == 0xffff else f"{x * TICK_US / 1000:.3f} ms"
    print(f"diag:        modes {modes_text(d['modes'])} (at configuration {modes_text(d['modes_cfg'])})"
          f"   uptime {d['uptime_s']} s   sink HPD qualification {d['hpd_qual_ms']} ms")
    print(f"  sink HPD:  edges {d['hpd_edges']}, shortest level {t(d['hpd_min_pulse'])},"
          f" qualified changes {d['hpd_qual_changes']}, last edge at {d['t_hpd']} s")
    print(f"  src HPD:   drops by sink {d['drop_sink']}, BTN2/JTAG {d['drop_kick']},"
          f" EDID replug {d['drop_replug']}, last at {d['t_drop']} s")
    print(f"  repeater:  blanks {d['blanks']} (longest {t(d['blank_max']) if d['blank_max'] else '0'}),"
          f" lane unlocks {d['lane_unlocks']}, last blank at {d['t_blank']} s")
    print(f"  RX MMCM:   LOCKED lows {d['lock_lows']} (longest {t(d['lock_low_max']) if d['lock_low_max'] else '0'}),"
          f" last at {d['t_lock']} s; RX resets {d['rx_resets']} (last at {d['t_rx_reset']} s),"
          f" TX resets {d['tx_resets']}, TX resyncs {d['resyncs']}, msys/IDELAYCTRL losses {d['clk_losses']}")
    print(f"  buttons:   BTN0 {d['btn0']}, BTN2 {d['btn2']}")


def parse_modes(txt, cur):
    m = cur
    for item in txt.split(","):
        k, _, val = item.partition("=")
        k = k.strip()
        if k not in MODE_BITS or val.strip() not in ("0", "1"):
            sys.exit(f"--modes: expected k=0|1 with k in {', '.join(MODE_BITS)}, got {item!r}")
        m = (m & ~(1 << MODE_BITS[k])) | (int(val) << MODE_BITS[k])
    return m


CLASSES = ["120-240 MHz (x5)", "60-120 MHz (x10)", "30-60 MHz (x20)", "15-30 MHz (x40)"]
DESIGNS = {2: "Phase 2 (receive + DVI re-encode)", 3: "Phase 3 (passthrough repeater)",
           4: "Phase 4 (passthrough repeater + audio capture)"}


def scan(ctrl=0, ir=0x02, w=W):
    """One DR scan of w bits on USER1 (ir 0x02; USER3 = 0x22); returns the captured status
    as an int. `ctrl` is shifted in and latched on Update-DR (USER1: bit 0 rescan, 1 clear,
    2 HPD, 3 EDID re-read; USER3: hdmi_diag's ctrl)."""
    words = [(ctrl >> (32 * i)) & 0xffffffff for i in range(w // 32)]
    dr = " ".join(f"32 0x{x:08x}" for x in words)
    cmd = ["openocd", "-f", str(CFG), "-c", "init",
           "-c", f"irscan zynq_pl.bs 0x{ir:02x}", "-c", f"puts [drscan zynq_pl.bs {dr}]",
           "-c", "irscan zynq_pl.bs 0x3f", "-c", "shutdown"]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    vals = None
    for line in (p.stdout + p.stderr).splitlines():
        toks = line.split()
        if len(toks) == w // 32 and all(re.fullmatch(r"[0-9a-fA-F]{8}", t) for t in toks):
            vals = [int(t, 16) for t in toks]
    if vals is None:
        sys.exit("openocd did not return a DR scan:\n" + p.stdout + p.stderr)
    return sum(v << (32 * i) for i, v in enumerate(vals))


def openocd(tcl, timeout=120):
    """Run OpenOCD with a Tcl script; return the payloads of lines 'SCAN <hex...>'."""
    with tempfile.NamedTemporaryFile("w", suffix=".tcl", delete=False) as f:
        f.write("init\n" + tcl + "irscan zynq_pl.bs 0x3f\nshutdown\n")
        name = f.name
    try:
        p = subprocess.run(["openocd", "-f", str(CFG), "-f", name], capture_output=True, text=True,
                           timeout=timeout)
    finally:
        Path(name).unlink()
    out = [ln.split()[1:] for ln in (p.stdout + p.stderr).splitlines() if ln.startswith("SCAN ")]
    if not out:
        sys.exit("openocd did not return a DR scan:\n" + p.stdout + p.stderr)
    return out


def drscan_tcl(nbits, ctrl):
    """A USER2 drscan of nbits (multiple of 32): zeros, ctrl in the last 32 bits."""
    n = nbits // 32
    return "puts \"SCAN [drscan zynq_pl.bs" + " 32 0" * (n - 1) + f" 32 0x{ctrl:08x}]\"\n"


def join_fields(toks):
    return sum(int(t, 16) << (32 * i) for i, t in enumerate(toks))


def audio_status(ctrl=0):
    """Optional command, then snapshot + read of the USER2 register."""
    W = audcap.W_AUDIO
    tcl = "irscan zynq_pl.bs 0x03\n"
    if ctrl:
        tcl += drscan_tcl(W, ctrl)
    tcl += drscan_tcl(W, audcap.C_SNAP) + drscan_tcl(W, 0)
    return audcap.decode_status(join_fields(openocd(tcl)[-1]))


def audio_readout(nwords, chunk=1024):
    """Read capture RAM words 0..nwords-1 (status scan sets the first address,
    each bulk scan carries the next chunk's address in its last 32 bits)."""
    W = audcap.W_AUDIO
    chunk = min(chunk, nwords)
    tcl = "irscan zynq_pl.bs 0x03\n" + drscan_tcl(W, audcap.ctrl_addr(0))
    for k in range(0, nwords, chunk):
        tcl += drscan_tcl(W + 64 * chunk, audcap.ctrl_addr(k + chunk))
    words = []
    for toks in openocd(tcl, timeout=600)[1:]:
        v = join_fields(toks) >> W
        words += [(v >> (64 * i)) & ((1 << 64) - 1) for i in range(chunk)]
    return words[:nwords]


def show_audio(a):
    if a["magic"] != audcap.MAGIC:
        print(f"audio:       no audio register on USER2 (magic {a['magic']:08x})")
        return
    fs = audcap.FS_CODES.get(a["fs_code"])
    print(f"audio:       fs {a['fs_hz']} Hz (code {a['fs_code']} = {fs or 'none'})   ACR N {a['acr_n']} CTS {a['acr_cts']}"
          f"{'' if a['acr_valid'] else ' (no ACR since the last RX reset)'}   TMDS {a['tmds_khz_px']} kHz (decoder)")
    print(f"             samples {a['cnt_smp']}   last L {a['last_l']:06x} R {a['last_r']:06x} flags {a['last_flags']:03x}"
          f"   channel status L {a['cs_l']:016x} R {a['cs_r']:016x}{'' if a['cs_valid'] else ' (none)'}")
    print(f"packets:     {a['cnt_pkt']}  null {a['cnt_null']}  ACR {a['cnt_acr']}  AVI {a['cnt_avi']}  AIF {a['cnt_aif']}"
          f"  other {a['cnt_other']} (last type {a['other_type']:02x})"
          + (f"   (counters span {a['rx_resets']} RX resets)" if a.get('version', 1) >= 2 else ""))
    if a.get("version", 1) >= 2:
        print(f"             continuing an island without a start marker {a['cnt_nomark']} (normal for some sources)")
    print(f"errors:      framing {a['cnt_frm']}  hdr corrected {a['cnt_hdr_corr']} bad {a['cnt_hdr_bad']}"
          f"  sub corrected {a['cnt_sub_corr']} bad {a['cnt_sub_bad']}  parity {a['cnt_perr']}  B {a['cnt_blk_err']}"
          f"  layout1 {a['cnt_aud_l1']}  ACR {a['cnt_acr_bad']}  AVI {a['cnt_avi_bad']}  AIF {a['cnt_aif_bad']}")
    avi = a["avi_pb"].to_bytes(28, "little")
    aif = a["aif_pb"].to_bytes(28, "little")
    print(f"AVI:         {'valid' if a['avi_valid'] else 'none'}  HB {a['avi_hdr']:06x}  PB0.. {avi[:16].hex(' ')}")
    print(f"AIF:         {'valid' if a['aif_valid'] else 'none'}  HB {a['aif_hdr']:06x}  PB0.. {aif[:12].hex(' ')}")
    print(f"FIFO:        level {a['fifo_wlevel']} (max {a['fifo_wmax']})  blocks {a['fifo_blocks']}"
          f"  dropped {a['fifo_ovf']} (+{a['cdc_ovf']} at the clock crossing)  drained {a['fifo_drained']}{'  HOLD' if a['fifo_hold'] else ''}"
          + (f"\n             skipped at RX resets {a['cdc_skip']} (discontinuity, not steady-state loss)"
             if a.get('version', 1) >= 2 else ""))
    print(f"PTS:         {a['pts']} ({a['pts'] / 90000:.3f} s)   pixel domain {a['pts_px']}")
    print(f"capture:     {audcap.CAP_STATES[a['cap_state']]}, {a['cap_count']} of {1 << a['cap_aw']} words")
    print(f"snapshot:    seq sys {a['sys_seq']} pixel {a['px_seq']}"
          f"{'' if a['sys_seq'] == a['px_seq'] else '  (pixel domain did not respond: no RX clock?)'}")


def capture(base, imm, ref, timeout):
    a = audio_status(audcap.C_ARM | (audcap.C_IMM if imm else 0))
    t0 = time.time()
    while a["cap_state"] != 3:
        if time.time() - t0 > timeout:
            sys.exit(f"capture not done after {timeout} s: {audcap.CAP_STATES[a['cap_state']]}, "
                     f"{a['cap_count']} words (audio playing? sample count {a['cnt_smp']})")
        time.sleep(0.2)
        a = audio_status()
    n = 1 << a["cap_aw"]
    words = audio_readout(n)
    base = Path(base)
    base.with_suffix(".bin").write_bytes(b"".join(w.to_bytes(8, "little") for w in words))
    blocks = audcap.parse_words(words)
    frames = [(l, r) for b in blocks for l, r, _ in b["samples"]]
    codes = sorted({b["fs_code"] for b in blocks})
    rate = audcap.FS_CODES.get(blocks[-1]["fs_code"]) or a["fs_hz"] or 48000
    audcap.write_wav(base.with_suffix(".wav"), frames, rate)
    lines = [f"{len(words)} words, {len(blocks)} blocks, {len(frames)} frames, fs codes {codes}, wav at {rate} Hz"]
    errs = {"ecc": 0, "parity": 0, "validity": 0}
    for b in blocks:
        for _, _, fl in b["samples"]:
            errs["ecc"] += fl >> 10 & 1
            errs["parity"] += (fl >> 4 & 1) | (fl >> 8 & 1)
            errs["validity"] += (fl >> 1 & 1) | (fl >> 5 & 1)
    lines.append(f"sample flags: ECC-uncorrectable {errs['ecc']}, parity {errs['parity']}, V set {errs['validity']}")
    for i, b in enumerate(blocks):
        bpos = [k for k, s in enumerate(b["samples"]) if s[2] & 1]
        d = ""
        if i and b["pts"] is not None and blocks[i - 1]["pts"] is not None:
            d = f" dPTS {(b['pts'] - blocks[i - 1]['pts']) % (1 << 33)}"
        lines.append(f"  block seq {b['seq']} fs {b['fs_code']} n {len(b['samples'])} PTS {b['pts']}{d}"
                     f" disc {b['disc']} dropped {b['dropped']} B at {bpos}")
    if ref:
        reference, ref_rate = audcap.read_wav_24(ref)
        if ref_rate != rate:
            lines.append(f"NOTE: reference is {ref_rate} Hz, capture {rate} Hz")
        for k, r in enumerate(audcap.compare(audcap.runs_from_blocks(blocks), reference)):
            if r.get("error"):
                lines.append(f"run {k}: {r['frames']} frames: {r['error']}")
            else:
                verdict = "BIT-EXACT" if r["mismatches"] == 0 else (f"{r['mismatches']} MISMATCHES (first at {r['first_mismatch']},"
                                                                   f" differing bits {r['diff_bits']:06x})")
                lines.append(f"run {k}: {r['frames']} frames at reference frame {r['offset']}: {verdict}")
    base.with_suffix(".txt").write_text("\n".join(lines) + "\n")
    print("\n".join(lines[:3] + [ln for ln in lines if ln.startswith(("run", "NOTE"))]))
    print(f"wrote {base.with_suffix('.wav')}, {base.with_suffix('.bin')}, {base.with_suffix('.txt')}")


def read_stable():
    a = scan()
    for _ in range(5):
        b = scan()
        if a == b:
            return a
        a = b
    return a


def decode(v):
    return {k: (v >> lsb) & ((1 << w) - 1) for k, (lsb, w) in FIELDS.items()}


# CEA-861 timings by (h_active, v_active, h_total, v_total, interlaced) -> (name, VIC at the
# integer rate, nominal integer refresh). Modes that share a pixel clock (1080p60/50, 720p60/50,
# 1080p30/25/24) differ only in their blanking, so the totals identify them.
CEA = {
    (640, 480, 800, 525, 0): ("640x480p", 1, 60),
    (720, 480, 858, 525, 0): ("480p", 2, 60),
    (720, 576, 864, 625, 0): ("576p", 17, 50),
    (1280, 720, 1650, 750, 0): ("720p", 4, 60),
    (1280, 720, 1980, 750, 0): ("720p", 19, 50),
    (1920, 1080, 2200, 1125, 1): ("1080i", 5, 60),
    (1920, 1080, 2640, 1125, 1): ("1080i", 20, 50),
    (1920, 1080, 2200, 1125, 0): ("1080p", 16, 60),
    (1920, 1080, 2640, 1125, 0): ("1080p", 31, 50),
    (1920, 1080, 2750, 1125, 0): ("1080p", 32, 24),
}


def cea_mode(f, hz):
    """Name the CEA-861 mode on the wire, e.g. '1080p50 (CEA VIC 31)'."""
    key = (f["h_active"], f["v_active"], f["h_total"], f["v_total"], int(bool(f["interlaced"])))
    if key not in CEA:
        return "(not a CEA-861 timing in the table)"
    name, vic, base = CEA[key]
    # 1080p24/25/30 share 1080p's totals with different clocks: pick the integer rate nearest
    rate = min((24, 25, 30, 50, 60), key=lambda r: abs(hz - r)) if key[2] in (2200, 2640, 2750) else base
    if key[:4] == (1920, 1080, 2200, 1125) and rate == 30:
        vic = 34
    elif key[:4] == (1920, 1080, 2640, 1125) and rate == 25:
        vic = 33
    fractional = abs(hz - rate * 1000 / 1001) < abs(hz - rate)      # 59.94, 29.97, 23.976 ...
    shown = f"{rate * 1000 / 1001:.3f}".rstrip("0").rstrip(".") if fractional else f"{rate}"
    return f"= {name}{shown} (CEA VIC {vic}{', 1000/1001 rate' if fractional else ''})"


EDID_RESULTS = {0: "ok", 1: "no monitor (NAK)", 2: "SCL stretch timeout", 3: "base checksum wrong",
                4: "header/version wrong", 5: "extension checksum wrong", 6: "CEA block unparseable",
                15: "no read yet"}


def edid_proxy_text(v):
    """Decode edid_proxy's status word (rtl/hdmi/README.md, "EDID proxy")."""
    if v == 0:
        return None
    res = v & 15
    pref = ("preferred DTD replaced by another of the monitor's" if v >> 8 & 1 else
            "preferred DTD replaced by a builtin one" if v >> 9 & 1 else "preferred DTD kept")
    return (f"last read {EDID_RESULTS.get(res, res)} (attempts {(v >> 14 & 3) + 1}),"
            f" serving {'the proxied monitor EDID' if v >> 4 & 1 else 'edid.hex (fallback)'} (bank {v >> 5 & 1})"
            f"{', HOLDING source HPD low' if v >> 6 & 1 else ''}\n"
            f"             sink HPD (debounced) {v >> 7 & 1}   extensions {v >> 11 & 7}"
            f"{' (CEA block used)' if v >> 10 & 1 else ''}   {pref}"
            f"   acquisitions {v >> 16 & 255}   served-EDID changes {v >> 24 & 255}")


def show(f):
    if f["magic"] != 0x48444D49:
        print(f"no USER1 HDMI register (magic {f['magic']:08x}): no Phase 2-4 HDMI bitstream is loaded. A mode A bitstream "
              "has no USER1 register (and its builds since cp29 have no --diag counters either): read its HDMI status with "
              "`mirrorctl --board 192.168.2.254 status` (hdmi_st, hdmi_mode, hdmi_khz) or the board-test package's "
              "`hdmi_st` (tools/boardtest run.sh).")
        return
    print(f"design:      {DESIGNS.get(f['design'], f['design'])}")
    print(f"rx clock:    {f['rx_clock_khz'] / 1000:.3f} MHz (raw TMDS clock)   MMCM class "
          f"{CLASSES[f['rx_class']]}{'' if f['rx_class_valid'] else ' (not configured/locked)'}"
          f"   {'locked' if f['rx_mmcm_locked'] else 'UNLOCKED'}")
    print(f"             reprograms {f['mmcm_reprograms']}   lock-loss resets {f['mmcm_relocks']}"
          f"   DRP {'ERROR' if f['drp_error'] else 'ok'}   IDELAYCTRL {'ready' if f['idelayctrl_rdy'] else 'NOT READY'}")
    if f['tx_ok'] or f['tx_pll_locked'] or f['tx_pll_relocks'] or f['tx_cdc_slips']:
        print(f"tx clock:    clean-up PLL {'locked' if f['tx_pll_locked'] else 'UNLOCKED'}"
              f"   TX {'running' if f['tx_ok'] else 'OFF'}   PLL restarts {f['tx_pll_relocks']}"
              f"   elastic-buffer re-centres {f['tx_cdc_slips']}{'+' if f['tx_cdc_slips'] == 63 else ''}")
    print(f"lanes:       locked {f['lane_locked']:03b} (lane 2..0)   deskew {'locked' if f['deskew_locked'] else 'no'}"
          f"   delays {f['deskew_d0']},{f['deskew_d1']},{f['deskew_d2']}   relocks {f['deskew_relocks']}")
    for i in range(3):
        print(f"  lane {i}:    eye {f[f'eye_len{i}']:2d} taps from tap {f[f'eye_start{i}']:2d}"
              f" (centre {f[f'eye_start{i}'] + f[f'eye_len{i}'] // 2:2d}), bit offset {f[f'offset{i}']},"
              f" scans {f[f'scans{i}']},  invalid {f[f'err_invalid{i}']}, disparity {f[f'err_disp{i}']}")
    print(f"mode:        {f['h_active']}x{f['v_active']} of {f['h_total']}x{f['v_total']}"
          f"{' interlaced' if f['interlaced'] else ''}  hsync {'+' if f['h_pol'] else '-'}"
          f" vsync {'+' if f['v_pol'] else '-'}")
    if f["h_total"] and f["v_total"]:
        hz = f["rx_clock_khz"] * 1000 / (f["h_total"] * f["v_total"])
        # rx_clock_khz moves in 8 kHz steps (rx_clock_ctrl), so the refresh is +-hz*8/khz
        step = hz * 8 / max(f["rx_clock_khz"], 1)
        print(f"             refresh {hz:.3f} Hz (+-{step:.3f} from the 8 kHz clock step)"
              f"   {cea_mode(f, hz)}")
    print(f"stream:      {'HDMI (data islands)' if f['hdmi_mode'] else 'DVI'}   islands/frame {f['islands_per_frame']}"
          f"   frame CRC {f['frame_crc']:08x}   frames {f['frames']}")
    print(f"HPD/EDID:    source HPD out {f['source_hpd_out']}   sink HPD pin {f['sink_hpd_pin']}"
          f"   EDID bytes read {f['edid_reads']}")
    ep = edid_proxy_text(f["edid_proxy"])
    if ep:
        print(f"EDID proxy:  {ep}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--watch", type=float, metavar="S")
    ap.add_argument("--clear", action="store_true")
    ap.add_argument("--rescan", action="store_true")
    ap.add_argument("--hpd", action="store_true")
    ap.add_argument("--edid-rescan", action="store_true", help="EDID proxy: re-read the monitor's EDID")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--audio", action="store_true", help="audio status only (Phase 4 bitstream)")
    ap.add_argument("--capture", metavar="BASE", help="capture PCM -> BASE.wav/.bin/.txt")
    ap.add_argument("--immediate", action="store_true", help="capture from the next word, not a block header")
    ap.add_argument("--ref", metavar="WAV", help="with --capture: compare with this reference file")
    ap.add_argument("--timeout", type=float, default=30)
    ap.add_argument("--aclear", action="store_true", help="clear the audio decoder/FIFO counters")
    ap.add_argument("--hold", action="store_true", help="stop draining the audio FIFO")
    ap.add_argument("--release", action="store_true", help="drain the audio FIFO again")
    ap.add_argument("--flush", action="store_true", help="empty the audio FIFO")
    ap.add_argument("--diag", action="store_true", help="drop-out diagnostics only (USER3; also mode A)")
    ap.add_argument("--diag-clear", action="store_true", help="clear the drop-out diagnostic counters")
    ap.add_argument("--modes", metavar="K=V,...", help="fix mode bits: hpdq, lockf, txsplit, txresync")
    a = ap.parse_args()
    if a.diag_clear or a.modes:
        d = read_diag()
        if d is None:
            sys.exit("no drop-out diagnostics (USER3) in this bitstream")
        ctrl = 1 if a.diag_clear else 0
        if a.modes:
            ctrl |= 2 | parse_modes(a.modes, d["modes"]) << 4
        scan(ctrl, IR_DIAG, W_DIAG_LITE if d.get("version") == 2 else W_DIAG)   # the register's own length
        print("sent:", ", ".join(x for x in (("diag clear" if a.diag_clear else ""),
                                            (f"modes {modes_text(ctrl >> 4)}" if a.modes else "")) if x))
        time.sleep(0.2)
        if not (a.diag or a.watch):
            d = read_diag()
            show_diag(d)
            return
    if a.diag:
        while True:
            d = read_diag()
            if d is None:
                sys.exit("no drop-out diagnostics (USER3) in this bitstream")
            if a.json:
                print(json.dumps({"time": time.time(), **{"diag_" + k: x for k, x in d.items()}}), flush=True)
            else:
                print(time.strftime("%H:%M:%S"))
                show_diag(d)
            if not a.watch:
                return
            time.sleep(a.watch)
    actl = ((audcap.C_CLEAR if a.aclear else 0) | (audcap.C_HOLD if a.hold else 0)
            | (audcap.C_RELEASE if a.release else 0) | (audcap.C_FLUSH if a.flush else 0))
    if a.capture:
        capture(a.capture, a.immediate, a.ref, a.timeout)
        return
    if actl or a.audio:
        f = audio_status(actl)
        if a.json:
            print(json.dumps({"time": time.time(), **f}))
        else:
            show_audio(f)
        return
    ctrl = (1 if a.rescan else 0) | (2 if a.clear else 0) | (4 if a.hpd else 0) | (8 if a.edid_rescan else 0)
    if ctrl:
        scan(ctrl)
        print("sent:", ", ".join(n for n, b in (("rescan", 1), ("clear", 2), ("hpd", 4), ("edid rescan", 8))
                                  if ctrl & b))
        time.sleep(0.5)
    while True:
        f = decode(read_stable())
        if f["design"] >= 4 and f["magic"] == 0x48444D49:
            au = audio_status()
            f.update({"audio_" + k: v for k, v in au.items()})
        dg = read_diag() if f["magic"] == 0x48444D49 else None
        if dg:
            f.update({"diag_" + k: x for k, x in dg.items()})
        if a.json:
            print(json.dumps({"time": time.time(), **f}), flush=True)
        else:
            print(time.strftime("%H:%M:%S"))
            show(f)
            if f["design"] >= 4:
                show_audio(au)
            if dg:
                show_diag(dg)
        if not a.watch:
            break
        time.sleep(a.watch)


if __name__ == "__main__":
    main()
