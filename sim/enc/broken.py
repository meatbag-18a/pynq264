#!/usr/bin/env python3
"""Self-test of the sim/enc benches: every deliberately broken variant of the RTL (an
`ifdef ENC_BUG_*` in rtl/enc) must make its bench fail.

    source pynq/env.sh
    sim/enc/broken.py              # all variants (fast benches only)
    sim/enc/broken.py SEQ_PP REL   # some

Each variant builds in build/enc/cocotb_bug/<variant>/. Exit status 0 if every variant was
caught.
"""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# variant -> (bench, test filter, what is broken)
BUGS = {
    "FEED_EOL": ("feeder", "t1", "feeder: pix_eol on every MB"),
    "FEED_SWAP": ("feeder", "t1", "feeder: halves of a 64-bit beat swapped"),
    "FEED_FLUSH": ("feeder", "t3", "feeder: abort does not drain the issued read bursts"),
    "RD_LAST": ("refstore", "t1", "enc_axird: rd_last on every burst"),
    "WR_FLUSH": ("refstore", "t3", "enc_axiwr: flush leaves the open burst unfinished"),
    "WR_STRB": ("refstore", "t3", "enc_axiwr: flush beats written with full strobes"),
    "NAL_SPACE": ("nalwr", "t2", "enc_nalwr: no flow control against RD_PTR"),
    "NAL_FDONE": ("nalwr", "t1", "enc_nalwr: f_done before the B responses"),
    "NAL_128": ("nalwr", "t1", "enc_nalwr: bursts cross 128-byte boundaries"),
    "NAL_AVAIL": ("nalwr", "t1", "enc_nalwr: avail_r not decremented by the burst length"),
    "CDC_LOSE": ("cdc", None, "enc_cdc_bus: a change during a transfer is lost"),
    "SEQ_NOIDR": ("enc_stub", "t4", "enc_seq: no IDR after a dropped frame"),
    "SEQ_FN": ("enc_stub", "t2", "enc_seq: frame_num not 0 at an IDR"),
    "SEQ_PP": ("enc_stub", "t2", "enc_seq: reference buffers do not alternate"),
    "SEQ_QP": ("enc_stub", "t2", "enc_seq: QP taken at the previous frame's end"),
    "RST_NODRAIN": ("enc_stub", "t6", "enc_seq: soft reset does not wait for the AXI masters"),
    "IDX_FULL": ("enc_stub", "t5", "enc_seq: index pushed when full"),
    "REGS_POP": ("enc_stub", "t1", "enc_regs: IDX_POP on an empty index"),
    "REL": ("enc_stub", "t9", "enc_regs: no rel_valid for a frame that is not coded"),
    "FE_EN": ("enc_stub", "t8", "enc_regs: fe_enable falls while the encoder holds a buffer"),
}


def main(names):
    missed = []
    for name in names or list(BUGS):
        bench, filt, what = BUGS[name]
        env = dict(os.environ, BENCH_DEFINES="ENC_BUG_" + name, ENC_BUILD_ROOT=f"build/enc/cocotb_bug/{name}")
        if filt:
            env["COCOTB_TEST_FILTER"] = filt
        p = subprocess.run([str(ROOT / "sim/enc/run.py"), bench], env=env, capture_output=True, text=True)
        # a failed test, or a simulation-only invariant check ($fatal) that stops the simulator
        caught = p.returncode != 0 and ("FAILED: " + bench in p.stdout or "FATAL: " in p.stdout + p.stderr)
        print(f"{name:12s} {bench:9s} {'caught' if caught else 'NOT CAUGHT'}   ({what})", flush=True)
        if not caught:
            missed.append(name)
    if missed:
        print("NOT CAUGHT:", " ".join(missed))
        return 1
    print("all broken variants caught")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
