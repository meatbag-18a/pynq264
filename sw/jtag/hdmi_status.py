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
    sw/jtag/hdmi_status.py --json        # machine-readable

Multi-bit fields from the recovered-clock domain are snapshots refreshed
about every 7 ms and captured asynchronously, so a reading is taken twice
and repeated until two agree.
"""
import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path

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
}
CLASSES = ["120-240 MHz (x5)", "60-120 MHz (x10)", "30-60 MHz (x20)", "15-30 MHz (x40)"]
DESIGNS = {2: "Phase 2 (receive + DVI re-encode)", 3: "Phase 3 (passthrough repeater)"}


def scan(ctrl=0):
    """One 512-bit DR scan; returns the captured status as an int. `ctrl`
    is shifted in and latched on Update-DR (bit 0 rescan, 1 clear, 2 HPD)."""
    words = [(ctrl >> (32 * i)) & 0xffffffff for i in range(W // 32)]
    dr = " ".join(f"32 0x{w:08x}" for w in words)
    cmd = ["openocd", "-f", str(CFG), "-c", "init",
           "-c", "irscan zynq_pl.bs 0x02", "-c", f"puts [drscan zynq_pl.bs {dr}]",
           "-c", "irscan zynq_pl.bs 0x3f", "-c", "shutdown"]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    vals = None
    for line in (p.stdout + p.stderr).splitlines():
        toks = line.split()
        if len(toks) == W // 32 and all(re.fullmatch(r"[0-9a-fA-F]{8}", t) for t in toks):
            vals = [int(t, 16) for t in toks]
    if vals is None:
        sys.exit("openocd did not return a DR scan:\n" + p.stdout + p.stderr)
    return sum(v << (32 * i) for i, v in enumerate(vals))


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


def show(f):
    if f["magic"] != 0x48444D49:
        print(f"no HDMI design found (magic {f['magic']:08x}); is the Phase 2/3 bitstream loaded?")
        return
    print(f"design:      {DESIGNS.get(f['design'], f['design'])}")
    print(f"rx clock:    {f['rx_clock_khz'] / 1000:.3f} MHz (raw TMDS clock)   MMCM class "
          f"{CLASSES[f['rx_class']]}{'' if f['rx_class_valid'] else ' (not configured/locked)'}"
          f"   {'locked' if f['rx_mmcm_locked'] else 'UNLOCKED'}")
    print(f"             reprograms {f['mmcm_reprograms']}   lock-loss resets {f['mmcm_relocks']}"
          f"   DRP {'ERROR' if f['drp_error'] else 'ok'}   IDELAYCTRL {'ready' if f['idelayctrl_rdy'] else 'NOT READY'}")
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
        print(f"             refresh {f['rx_clock_khz'] * 1000 / (f['h_total'] * f['v_total']):.3f} Hz")
    print(f"stream:      {'HDMI (data islands)' if f['hdmi_mode'] else 'DVI'}   islands/frame {f['islands_per_frame']}"
          f"   frame CRC {f['frame_crc']:08x}   frames {f['frames']}")
    print(f"HPD/EDID:    source HPD out {f['source_hpd_out']}   sink HPD pin {f['sink_hpd_pin']}"
          f"   EDID bytes read {f['edid_reads']}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--watch", type=float, metavar="S")
    ap.add_argument("--clear", action="store_true")
    ap.add_argument("--rescan", action="store_true")
    ap.add_argument("--hpd", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    ctrl = (1 if a.rescan else 0) | (2 if a.clear else 0) | (4 if a.hpd else 0)
    if ctrl:
        scan(ctrl)
        print("sent:", ", ".join(n for n, b in (("rescan", 1), ("clear", 2), ("hpd", 4)) if ctrl & b))
        time.sleep(0.5)
    while True:
        f = decode(read_stable())
        if a.json:
            print(json.dumps({"time": time.time(), **f}))
        else:
            print(time.strftime("%H:%M:%S"))
            show(f)
        if not a.watch:
            break
        time.sleep(a.watch)


if __name__ == "__main__":
    main()
