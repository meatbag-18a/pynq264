#!/usr/bin/env python3
"""Transaction-level cycle model of the Phase 6b mode A H.264 core (A3).

Checks the cycle budget of the architecture in docs/h264-core.md before any
RTL exists: 408 cycles/MB at 100 MHz for 1080p30, target <= 370 worst case
up to 1,100 bits/MB. Pure Python, no dependencies; a full report takes
seconds.

Inputs are per-MB statistics from real streams (sim/h264/mbstats.py: MB
bits, header bits and, per residual block, the length of every CAVLC
syntax element), so the bitstream side is driven by real token counts and
lengths, not by a bits/MB average.

Two configurations go through the same machinery:

  old   the hardh264 intra core as measured in A1 (06b-results.md step 3),
        in CLK2 units: fixed I4x4 loop (block periods 47/56/66), xbuffer
        rules (one luma MB, blocks 12-15 wait for the previous MB's whole
        output), h264cavlc (1 coeff/CLK2 in, 16+2 per block, 3 banks, one
        token per CLK out), h264tobytes (ceil(VL/4) CLK per token, READY
        while < 24 tokens queued), row-end drain on NEWLINE. Validates the
        model against A1's per-MB periods and the 1080p corpus CLK2/MB.
  new   the proposed core, in cycles of one 100 MHz clock: MB-level stages
        analysis (S1) -> transform loop (S2, block-level list scheduler
        with loop latency L and true intra dependencies) -> coefficient
        buffer (D MB slots) -> bitstream (S3: header writer + CAVLC engine
        + packer, token level, valid/ready FIFOs).

Usage (source pynq/env.sh first, or any python3 >= 3.8):

    sim/h264/cycle_model.py                    # full report (markdown)
    sim/h264/cycle_model.py --section validate # old-core validation only
    sim/h264/cycle_model.py --section budget   # per-MB-type budget table
    sim/h264/cycle_model.py --section sweep    # cycles/MB vs bits/MB
    sim/h264/cycle_model.py --section corpus   # corpus-like profiles
    sim/h264/cycle_model.py --section p60      # 1080p60 GOP check
    sim/h264/cycle_model.py --scheme r1        # S3 words: r1b (default, h264_cavlc.v
                                               # since R1b), r1 (R1), greedy (A3)
    sim/h264/cycle_model.py --scheme greedy -K 1   # A3 engine, levels per cycle
    sim/h264/cycle_model.py --rows 0           # whole frames (slower)
    sim/h264/cycle_model.py -L 20 --order zorder   # change a parameter

Per-MB statistics are read from build/h264/mbstats/*.json.gz (frame 0 of
the *_6b corpus runs) and the A1 strips (--a1-dir). Make them with:

    for d in build/h264/runs/*_6b; do for q in 12 16 20 24 28; do
      sim/h264/mbstats.py $d/hh_qp$q/stream.264 \\
        -o build/h264/mbstats/$(basename $d)_qp$q.json.gz; done; done
    sim/h264/mbstats.py A1STRIP.264 --size 320x32 -o build/h264/mbstats/a1_NAME.json.gz
"""
import argparse
import bisect
import glob
import gzip
import json
import math
import os
import random
import statistics
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STATS = ROOT / "build/h264/mbstats"

# ---------------------------------------------------------------------------
# Per-MB statistics
# ---------------------------------------------------------------------------
# A block record (from mbstats.py): [kind, TotalCoeff, TrailingOnes, ct_len,
# [level lengths], tz_len, [run_before lengths]]; kind L (I4x4 luma), D
# (Intra16x16 DC), A (I16 AC), c (chroma DC), a (chroma AC).


_KIND = {"L": 0, "D": 1, "A": 2, "c": 3, "a": 4}
_KINDS = "LDAca"


class MB:
    """One macroblock, compact: type, bits, header bits and the residual
    blocks packed into bytes (kind, TC, T1, ct_len, n_levels, level lens...,
    tz_len, n_runs, run lens...). mb["blk"] decodes the blocks on demand."""
    __slots__ = ("t", "bits", "hdr", "blob")

    def __init__(self, t, bits, hdr, blk):
        self.t, self.bits, self.hdr = t, bits, hdr
        self.blob = blk if isinstance(blk, bytes) else encode_blocks(blk)

    def __getitem__(self, k):
        return decode_blocks(self.blob) if k == "blk" else getattr(self, k)


def encode_blocks(blk):
    out = bytearray()
    for kind, tc, t1, ctl, lv, tzl, rb in blk:
        out += bytes([_KIND[kind], tc, t1, ctl, len(lv)]) + bytes(lv) + bytes([tzl, len(rb)]) + bytes(rb)
    return bytes(out)


def decode_blocks(b):
    out = []
    i = 0
    while i < len(b):
        kind, tc, t1, ctl, nl = b[i:i + 5]
        i += 5
        lv = list(b[i:i + nl])
        i += nl
        tzl, nr = b[i], b[i + 1]
        i += 2
        out.append((_KINDS[kind], tc, t1, ctl, lv, tzl, list(b[i:i + nr])))
        i += nr
    return out


_CACHE = {}
_TCODE = {"I4": 0, "I16": 1, "P": 2, "S": 3}
_TNAME = ["I4", "I16", "P", "S"]


def _bin_path(path):
    return Path(str(path).replace(".json.gz", ".mbs.bin"))


def load_stats(path, rows=0):
    """(mbw, mbh, [MB]) of frame 0; rows > 0: only that many MB rows from
    the middle of the frame. Reads a compact binary copy (.mbs.bin, made on
    first use next to the .json.gz); windows are cached, whole frames not."""
    key = (str(path), rows)
    if key in _CACHE:
        return _CACHE[key]
    bp = _bin_path(path)
    if not bp.exists() or bp.stat().st_mtime < Path(path).stat().st_mtime:
        mbw, mbh, mbs = _load_json(path, 0)
        with open(bp, "wb") as f:
            f.write(struct.pack("<4sHHI", b"MBS1", mbw, mbh, len(mbs)))
            for m in mbs:
                f.write(struct.pack("<BHHH", _TCODE[m.t], m.bits, m.hdr, len(m.blob)) + m.blob)
        del mbs
    with open(bp, "rb") as f:
        data = f.read()
    _, mbw, mbh, n = struct.unpack_from("<4sHHI", data, 0)
    lo, hi = 0, n
    if rows:
        r0 = max(0, mbh // 2 - rows // 2)
        lo, hi = r0 * mbw, min(n, (r0 + rows) * mbw)
    i = 12
    mbs = []
    for k in range(hi):
        t, bits, hdr, ln = struct.unpack_from("<BHHH", data, i)
        i += 7
        if k >= lo:
            mbs.append(MB(_TNAME[t], bits, hdr, data[i:i + ln]))
        i += ln
    res = (mbw, mbh, mbs)
    if rows:
        _CACHE[key] = res
    return res


def _load_json(path, rows=0):
    """(mbw, mbh, [MB]) of frame 0; rows > 0: only that many MB rows from the
    middle of the frame. Streams the JSON one MB at a time (low memory);
    windows are cached, whole frames are not."""
    with gzip.open(path, "rt") as f:
        text = f.read()
    i = text.index('"mbs":[') + 7
    head = text[:i]
    mbw = int(head.split('"mbw":')[1].split(",")[0])
    mbh = int(head.split('"mbh":')[1].split(",")[0])
    n_rows = mbh
    lo, hi = 0, mbw * mbh
    if rows:
        r0 = max(0, n_rows // 2 - rows // 2)
        lo, hi = r0 * mbw, min(mbw * mbh, (r0 + rows) * mbw)
    dec = json.JSONDecoder()
    mbs = []
    n = 0
    while text[i] != "]" and n < hi:
        d, i = dec.raw_decode(text, i)
        if n >= lo:
            mbs.append(MB(d["t"], d["bits"], d["hdr"], d["blk"]))
        n += 1
        if text[i] == ",":
            i += 1
    del text
    return mbw, mbh, mbs


def block_len(blk):
    return {"L": 16, "D": 16, "A": 15, "c": 4, "a": 15}[blk[0]]


def tokens_old(blk):
    """h264cavlc output words (VL of each): coeff_token, T1 signs, one per
    level, total_zeros, all run_befores in one word."""
    _, tc, t1, ctl, lv, tzl, rb = blk
    out = [ctl]
    if tc:
        if t1:
            out.append(t1)
        out.extend(lv)
        if tzl:
            out.append(tzl)
        if rb:
            out.append(sum(rb))
    return out


def tokens_new(blk, levels_per_token=1, maxbits=32):
    """Words of the proposed CAVLC engine. K = levels_per_token:
      K = 1: coeff_token + T1 signs in one word, one word per level,
             total_zeros + all run_befores in words of <= maxbits;
      K > 1: the engine codes up to K levels per cycle and packs the
             block's syntax elements in order into words of <= maxbits,
             at most K levels per word (coeff_token/T1 signs and
             total_zeros/run_before ride along)."""
    _, tc, t1, ctl, lv, tzl, rb = blk
    if not tc:
        return [ctl]
    if levels_per_token == 1:
        out = [ctl + t1] + list(lv)
        w = 0
        for x in ([tzl] if tzl else []) + rb:
            if w + x > maxbits:
                out.append(w)
                w = 0
            w += x
        if w:
            out.append(w)
        return out
    out = []
    w, n = ctl + t1, 0
    for x in lv:
        if n == levels_per_token or w + x > maxbits:
            out.append(w)
            w, n = 0, 0
        w += x
        n += 1
    for x in ([tzl] if tzl else []) + rb:
        if w + x > maxbits:
            out.append(w)
            w = 0
        w += x
    if w:
        out.append(w)
    return out


_MAXC = {"L": 16, "D": 16, "A": 15, "c": 4, "a": 15}


def tokens_r1(blk, merged=False):
    """Words of h264_cavlc.v (K = 2 levels per token). merged = False: R1
    (78d327d..ddbe9db): coeff_token + T1 signs word, the non-trailing-one
    levels in pairs (a pair longer than 32 bits is two words), total_zeros
    + all run_before in one word. merged = True: R1b: max(1, ceil(levels /
    2)) tokens, coeff_token rides on the first, the run piece on the last;
    each token's pieces go out greedily in words of <= 32 bits.
    Returns (word lengths, token count)."""
    kind, tc, t1, ctl, lv, tzl, rb = blk
    run = tzl + sum(rb) if tc and tc != _MAXC[kind] else 0
    pairs = [lv[i:i + 2] for i in range(0, len(lv), 2)]
    if not merged:
        out = [ctl + t1]
        for pr in pairs:
            out += [sum(pr)] if sum(pr) <= 32 else pr
        if run:
            out.append(run)
        return out, len(pairs) + 1 + (1 if run else 0)
    toks = [[ctl + t1]] if not pairs else [([ctl + t1] if i == 0 else []) + pr for i, pr in enumerate(pairs)]
    out = []
    for i, pieces in enumerate(toks):
        w = []
        for x in pieces:                    # greedy grouping of coeff_token / level pieces
            if w and w[-1] + x <= 32:
                w[-1] += x
            else:
                w.append(x)
        if run and i == len(toks) - 1:      # run piece appended to the last word if it fits
            if w[-1] + run <= 32:
                w[-1] += run
            else:
                w.append(run)
        out += w
    return out, len(toks)


def header_words_r1(t, slice_p, coded):
    """h264_mbwriter.v: one header syntax element per word (Intra4x4 modes
    4 blocks per word): mb_skip_run (P slices), mb_type, I4 modes (4),
    intra chroma mode, mvd x/y (P), coded_block_pattern (not I16),
    mb_qp_delta (if coded residual or I16)."""
    if t == "S":
        return 0
    n = (1 if slice_p else 0) + 1
    n += {"I4": 4 + 1 + 1, "I16": 1, "P": 2 + 1}[t]
    return n + (1 if coded or t == "I16" else 0)


def header_tokens(hdr_bits, maxbits=32):
    """MB header (mb_skip_run .. mb_qp_delta) as words of <= maxbits."""
    return [min(maxbits, hdr_bits - i) for i in range(0, hdr_bits, maxbits)] if hdr_bits else []


# ---------------------------------------------------------------------------
# A token pipe: producer -> FIFO(depth) -> consumer, in order, O(tokens)
# ---------------------------------------------------------------------------
class TokenPipe:
    """Producer emits at most one token per `pcyc`; consumer takes token j
    for cost(j) cycles; FIFO of `depth` tokens between them, valid/ready
    (producer stalls when full). Times are integers."""

    def __init__(self, depth, pcyc=1):
        self.depth = depth
        self.pcyc = pcyc
        self.push = []      # push time of every token
        self.pop = []       # time the consumer takes it (leaves the FIFO)
        self.cons_end = 0
        self.last_push = -10**9

    def trim(self, t_low):
        """Forget tokens that left the FIFO before t_low (they no longer
        count for occupancy at t >= t_low); keeps memory bounded."""
        if len(self.pop) < 4 * self.depth + 4096:
            return
        k = bisect.bisect_left(self.pop, t_low)
        k = min(k, len(self.pop) - self.depth)
        if k > 0:
            del self.push[:k]
            del self.pop[:k]

    def put(self, t_avail, cost):
        j = len(self.push)
        t = max(t_avail, self.last_push + self.pcyc)
        if j >= self.depth:                     # wait for a free slot
            t = max(t, self.pop[j - self.depth])
        start = max(t + 1, self.cons_end)
        self.push.append(t)
        self.pop.append(start)
        self.last_push = t
        self.cons_end = start + cost
        return t

    def occupancy(self, t):
        return bisect.bisect_right(self.push, t) - bisect.bisect_right(self.pop, t)

    def first_time_below(self, t0, level):
        """Earliest t >= t0 with occupancy(t) < level (pops only lower it)."""
        if self.occupancy(t0) < level:
            return t0
        k = bisect.bisect_right(self.pop, t0)
        while k < len(self.pop):
            t = self.pop[k]
            if self.occupancy(t) < level:
                return t
            k += 1
        return max(t0, self.cons_end)


# ---------------------------------------------------------------------------
# Old core (CLK2 units), A1 configuration
# ---------------------------------------------------------------------------
OLD = dict(
    per_even=56, per_odd=47, per_mb=66,     # block periods (A1 loop table)
    write_lat=25,       # predictor first row -> block fully in xbuffer
    hdr_tokens=4,       # h264header words per MB (header VALID 9 CLK2/MB)
    in_idle=2,          # CLK2 between blocks at the cavlc input
    out_lat=2,          # CLK2 from last VIN to the first output word
    tok_clk2=2,         # one cavlc word per CLK
    banks=3,
    tb_fifo=64, tb_ready=24,
    newline_gap=41,     # xbuffer DONE -> next row's first residual row
)

ZORDER = [(0, 0), (1, 0), (0, 1), (1, 1), (2, 0), (3, 0), (2, 1), (3, 1),
          (0, 2), (1, 2), (0, 3), (1, 3), (2, 2), (3, 2), (2, 3), (3, 3)]


def old_core(mbs, mbw, p=OLD):
    """Returns (total CLK2, per-MB periods at the predictor, end times)."""
    pipe = TokenPipe(p["tb_fifo"], pcyc=p["tok_clk2"])
    bank_free = [0] * p["banks"]        # time each cavlc bank frees (output done)
    cav_in_free = 0                      # cavlc input port
    cav_out_end = 0                      # cavlc output port (one word per CLK)
    out_done_prev = 0                    # previous MB: all blocks read out
    read_end_prev = [0] * 16             # previous MB: time luma block k was read
    chroma_start_prev = 0
    s_prev15 = None
    starts = []
    for m, mb in enumerate(mbs):
        row_start = m % mbw == 0
        s = []
        for k in range(16):
            if k == 0:
                if s_prev15 is None:
                    nom = 0
                elif row_start:
                    nom = out_done_prev + p["newline_gap"]
                else:
                    nom = s_prev15 + p["per_mb"]
            else:
                nom = s[-1] + (p["per_even"] if (k - 1) % 2 == 0 else p["per_odd"])
            if m == 0 or row_start:
                ready = 0
            elif k < 12:
                ready = min(read_end_prev[k + 1], chroma_start_prev)
            else:
                ready = out_done_prev
            s.append(max(nom, ready))
        starts.append(s[0])
        s_prev15 = s[15]
        in_done = s[15] + p["write_lat"]
        # ---- output side of this MB: header, then luma, chroma DC, chroma AC
        t = max(in_done, out_done_prev)
        pipe.trim(t)
        hv = max(1, math.ceil(mb["hdr"] / p["hdr_tokens"]))
        for _ in range(p["hdr_tokens"]):
            t = pipe.put(t, 2 * math.ceil(hv / 4)) + p["tok_clk2"]
        read_end = [0] * 16
        chroma_start = None
        blocks = mb["blk"]
        for b, blk in enumerate(blocks):
            n = block_len(blk)
            # start: input port free, a free bank, tobytes READY
            tb = max(t, cav_in_free, min(bank_free))
            tb = pipe.first_time_below(tb, p["tb_ready"])
            if blk[0] in "ca" and chroma_start is None:
                chroma_start = tb
            ie = tb + n
            cav_in_free = ie + p["in_idle"]
            t = cav_in_free
            if b < 16:
                read_end[b] = ie
            # output words
            o = max(ie + p["out_lat"], cav_out_end)
            for vl in tokens_old(blk):
                o = pipe.put(o, 2 * math.ceil(vl / 4)) + p["tok_clk2"]
            cav_out_end = o
            i = bank_free.index(min(bank_free))
            bank_free[i] = o
        out_done_prev = cav_in_free - p["in_idle"]
        read_end_prev = read_end
        chroma_start_prev = chroma_start if chroma_start is not None else out_done_prev
    end = max(pipe.cons_end, cav_out_end)
    periods = [b - a for a, b in zip(starts, starts[1:])]
    return end, periods, starts


# ---------------------------------------------------------------------------
# New core (cycles at 100 MHz)
# ---------------------------------------------------------------------------
NEW = dict(
    # S2 transform loop
    L=14,               # last residual row of block N issued -> first row of a dependent block
    q_lat=7,            # last residual row -> its last quantised row in the coefficient buffer
    dc_luma=12,         # I16: last luma quantised -> DC levels quantised + dequantised (Hadamard, shared quantiser)
    dc_chroma=8,        # chroma 2x2 DC path, the same for chroma
    inv_lat=5,          # a block's dequantised rows -> its recon (inverse + add/clip)
    order="wavefront",  # wavefront | zorder | serial
    modes9=False,       # all 9 I4x4 modes (top-right dependency)
    # S1 analysis (64-PE SAD unit, 4 rows x 16 px per cycle)
    an_intra=70,        # I4x4 V/H/DC 12 + I16 V/H/DC 12 + plane 16 + chroma 8 + pipeline flushes
    an_decide=4,
    me_cand=6, me_ref=8, me_sad=4, me_flush=6,   # candidates, refinement points (8: even MVs, 24: +-2 all)
    an_mc=26,           # luma pred re-read 4 + flush 6 + chroma MC 16
    # S3 bitstream
    coef_slots=4,       # coefficient buffer depth (MBs)
    cav_load=4,         # cycles to load a 16-coefficient block (4 per cycle)
    cav_lat=2,          # load done -> first token
    levels_per_token=2, # K: levels coded per cycle (D11: K = 2)
    tok_fifo=16,        # engine -> packer FIFO (tokens)
    packer="token",     # token: 1 token (<= 32 bits)/cycle | tobytes: ceil(VL/4)/token
    engine="new",       # new | h264cavlc | h264cavlc2 (luma/chroma pair)
    cbp_skip=True,      # skip all-zero 8x8 / chroma per CBP (new core codes the real CBP)
    scheme="r1b",       # word scheme of engine "new": r1b (h264_cavlc.v since R1b), r1 (R1), greedy (A3 assumption)
    hdr_merge=0,        # MB header words saved by merging (r1/r1b)
    r1_load=4,          # r1/r1b: cycles per 4x4 block into the CAVLC (feeder: 1 row/cycle; R1's 4-row feed FIFO: ~5)
    r1_lat=6,           # r1/r1b: CAVLC a2c -> word in its output FIFO (T W U V S)
    r1_mb_gap=6,        # r1/r1b: CAVLC input bubble per MB (MB-writer/feeder hand-over; fitted to the S3 bench)
    r1_fifo=9,          # r1/r1b: tokens/words the CAVLC holds past P (T..S registers + 4-word FIFO)
    frame_overhead=2000,
)


def luma_deps(x, y, modes9):
    d = []
    if x:
        d.append((x - 1, y))
    if y:
        d.append((x, y - 1))
        if modes9 and x < 3 and ZORDER.index((x + 1, y - 1)) < ZORDER.index((x, y)):
            d.append((x + 1, y - 1))
    return d


def analysis_cycles(t, frame, p):
    c = p["an_intra"] + p["an_decide"]
    if frame == "P":
        c += (p["me_cand"] * p["me_sad"] + p["me_flush"]
              + p["me_ref"] * p["me_sad"] + p["me_flush"] + p["an_mc"])
    return c


class Loop:
    """Block-level list scheduler of the transform loop: one issue port
    (one 4-sample row per cycle, a block = 4 consecutive rows), true intra
    dependencies with latency L, I16 and chroma DC paths before their
    inverse. MB n+1 may issue as soon as the port is free (its intra blocks
    still wait for MB n's reconstruction)."""

    def __init__(self, p):
        self.p = p
        self.port = 0
        self.prev_right = [0] * 4       # recon time of the previous MB's x=3 luma blocks, per y
        self.prev_cright = 0            # previous MB's chroma recon done

    def mb(self, t, t_avail):
        p = self.p
        L = p["L"]
        intra = t in ("I4", "I16")
        rec = {}                        # (x,y) -> recon time
        issue = {}
        blocks = []
        for (x, y) in ZORDER:
            deps = []
            ext = 0
            if t == "I4":
                deps = luma_deps(x, y, p["modes9"])
                if x == 0:
                    ext = self.prev_right[y] + 2
            elif t == "I16":
                ext = max(self.prev_right) + 2
            blocks.append(("Y", (x, y), deps, ext))
        cext = self.prev_cright + 2 if intra else 0
        for c in range(8):
            blocks.append(("C", c, [], cext))
        if p["order"] == "serial":      # old-core style: every luma block waits for the previous one
            for i in range(1, 16):
                blocks[i] = (blocks[i][0], blocks[i][1], [blocks[i - 1][1]], blocks[i][3])
        pending = list(range(len(blocks)))
        port = max(self.port, t_avail)
        while pending:
            best = None
            for i in pending:
                kind, key, deps, ext = blocks[i]
                if any(d not in rec for d in deps):
                    continue
                e = max(port, ext, max((rec[d] + 2 for d in deps), default=0))
                if p["order"] in ("zorder", "serial") and kind == "Y":
                    # static z-order for luma: only the first pending luma block
                    first = next(j for j in pending if blocks[j][0] == "Y")
                    if i != first:
                        continue
                if best is None or e < best[0]:
                    best = (e, i)
            e, i = best
            kind, key, deps, ext = blocks[i]
            issue[(kind, key)] = e
            if kind == "Y":
                rec[key] = e + 3 + (L - 2)
            port = e + 4
            pending.remove(i)
        last_y = max(v for (k, _), v in issue.items() if k == "Y")
        last_c = max(v for (k, _), v in issue.items() if k == "C")
        coef_done = max(last_y, last_c) + p["q_lat"]
        if t == "I16":
            dc = last_y + p["q_lat"] + p["dc_luma"]
            coef_done = max(coef_done, dc)
            # inverse of the right column first, 4 cycles per block
            for r, y in enumerate(range(4)):
                rec[(3, y)] = dc + 4 * (r + 1) + p["inv_lat"]
        dcc = last_c + p["q_lat"] + p["dc_chroma"]
        coef_done = max(coef_done, dcc)
        self.prev_right = [rec[(3, y)] for y in range(4)]
        self.prev_cright = dcc + 4 * 8 + p["inv_lat"]
        self.port = port
        first = min(issue.values())
        return first, coef_done, port


def bitstream_blocks(mb, p):
    """Blocks the bitstream side reads for one MB, with their token lists."""
    out = []
    for blk in mb["blk"]:
        if p["cbp_skip"] and blk[1] == 0 and blk[0] in "ca":
            # with a real CBP an all-zero chroma part is not coded; keep it
            # simple: zero chroma blocks still cost their coeff_token word,
            # all-zero luma 8x8s are dropped below
            pass
        if p["engine"] == "new" and p["scheme"] in ("r1", "r1b"):
            out.append((blk, tokens_r1(blk, p["scheme"] == "r1b")[0]))
        elif p["engine"] == "new":
            out.append((blk, tokens_new(blk, p["levels_per_token"])))
        else:
            out.append((blk, tokens_old(blk)))
    if p["cbp_skip"]:
        # drop luma 8x8 groups and chroma parts that are all zero (CBP)
        keep = []
        luma = [b for b in out if b[0][0] in "LA"]
        for g in range(0, len(luma), 4):
            grp = luma[g:g + 4]
            if any(b[0][1] for b in grp):
                keep.extend(grp)
        keep = [b for b in out if b[0][0] == "D"] + keep
        cdc = [b for b in out if b[0][0] == "c"]
        cac = [b for b in out if b[0][0] == "a"]
        if any(b[0][1] for b in cac):
            keep += cdc + cac
        elif any(b[0][1] for b in cdc):
            keep += cdc
        out = keep
    return out


def new_core(mbs, mbw, types, frame, p, out_rate=None, seed=1):
    """Simulate a sequence of MBs; returns dict of per-MB timing lists.
    types[i]: I4 | I16 | P | S. out_rate: NAL consumer probability of ready
    per cycle (None: always ready)."""
    loop = Loop(p)
    eng = p["engine"]
    packer_cost = (lambda vl: 1) if p["packer"] == "token" else (lambda vl: math.ceil(vl / 4))
    r1s = eng == "new" and p["scheme"] in ("r1", "r1b")
    pipe = TokenPipe(p["r1_fifo"] if r1s else p["tok_fifo"], pcyc=1)
    a_end = 0
    b_slot_free = []            # time each MB's coefficient slot is released
    loop_first = []
    coef_done_l = []
    b_end_l = []
    a_end_l = []
    tok_end_prev = 0
    load_free = 0
    rng = random.Random(seed)
    r1 = dict(l_free=0, a_free=0, c_free=0)     # h264_cavlc.v stage state
    # h264cavlc engines: [input port free, bank free times, output end]
    engines = {k: [0, [0] * 3, 0] for k in ("luma", "chroma")}
    for n, mb in enumerate(mbs):
        t = types[n]
        # S1 analysis, MB-serial (needs MB n-1's decision); pred buffer 2 slots
        a_start = max(a_end, loop_first[n - 2] if n >= 2 else 0)
        a_end = a_start + analysis_cycles(t, frame, p)
        a_end_l.append(a_end)
        # S2 loop: needs a coefficient slot
        slot = b_slot_free[n - p["coef_slots"]] if n >= p["coef_slots"] else 0
        first, coef_done, _ = loop.mb(t, max(a_end, slot))
        if p.get("s3_only"):            # bitstream side alone: coefficients always there
            coef_done = 0
        loop_first.append(first)
        coef_done_l.append(coef_done)
        # S3 bitstream: MB header after the whole MB is quantised (CBP)
        tb = max(coef_done, tok_end_prev)
        pipe.trim(tb - 100000)
        if t == "S":
            b_slot_free.append(tb)
            b_end_l.append(tb)
            continue
        blocks = bitstream_blocks(mb, p)
        if eng == "new" and p["scheme"] in ("r1", "r1b"):
            hw = header_words_r1(t, frame == "P", bool(blocks)) - p["hdr_merge"]
            hdr = [32] * max(1, hw)
        else:
            hdr = header_tokens(mb["hdr"])
        for vl in hdr:
            tb = pipe.put(tb, packer_cost(vl)) + 1
        last_load = tb
        if eng == "new" and p["scheme"] in ("r1", "r1b"):
            # h264_cavlc.v: L loads a block (4 rows, chroma DC 1) -> A
            # (when A is free) -> C at a2c, which waits for the previous
            # block's last token and its run walker (2 codes/cycle); P
            # issues one token per cycle; tokens reach the output FIFO
            # cav_lat cycles later, one word per cycle out of S
            r1["l_free"] += p["r1_mb_gap"]
            for blk, toks in blocks:
                ntok = len(toks) if p["scheme"] == "r1" else tokens_r1(blk, True)[1]
                ld = max(coef_done, r1["l_free"])
                ld_end = ld + (1 if blk[0] == "c" else p["r1_load"])
                t_la = max(ld_end, r1["a_free"])
                r1["l_free"] = t_la
                a2c = max(t_la + 1, r1["c_free"])
                r1["a_free"] = a2c
                last_load = ld_end
                o = max(a2c + p["r1_lat"], tb)
                for vl in toks:
                    o = pipe.put(o, packer_cost(vl)) + 1
                tb = o
                # next block: after this one's tokens and walker, and no
                # further ahead than the pipeline holds
                r1["c_free"] = max(a2c + max(ntok, (len(blk[6]) + 2) // 2), o - p["r1_lat"] - p["r1_fifo"])
        elif eng == "new":
            # one engine: load (4 coeffs/cycle) the next block while emitting
            # (two block registers: block b loads while b-1 emits)
            emit_start_prev = tb
            for blk, toks in blocks:
                n_c = block_len(blk)
                ld = max(coef_done, load_free, emit_start_prev)
                load = 0 if blk[1] == 0 else math.ceil(n_c / 4) * p["cav_load"] // 4
                ld_end = ld + load
                load_free = ld_end
                last_load = ld_end
                o = max(ld_end + p["cav_lat"], tb)
                emit_start_prev = o
                for vl in toks:
                    o = pipe.put(o, packer_cost(vl)) + 1
                tb = o
        else:
            # h264cavlc at the full clock: 1 coeff/cycle in, 16+2 per block,
            # 3 banks, one word per cycle out; h264cavlc2: luma and chroma
            # engines in parallel, chroma words queued behind luma
            for blk, toks in blocks:
                key = "chroma" if (eng == "h264cavlc2" and blk[0] in "ca") else "luma"
                e = engines[key]
                n_c = block_len(blk)
                st = max(coef_done, e[0], min(e[1]))
                ie = st + n_c
                e[0] = ie + 2
                last_load = max(last_load, ie)
                o = max(ie + 2, e[2])
                ends = o + len(toks)
                e[2] = ends
                i = e[1].index(min(e[1]))
                e[1][i] = ends
                blk_toks = (o, toks)
                # into the packer in bitstream order
                o2 = max(o, tb)
                for vl in toks:
                    o2 = pipe.put(o2, packer_cost(vl)) + 1
                tb = o2
                e[1][i] = max(e[1][i], o2)
        b_slot_free.append(last_load)
        tok_end_prev = tb
        b_end_l.append(max(tb, pipe.cons_end))
    end = max(b_end_l[-1], pipe.cons_end) + p["frame_overhead"]
    return dict(end=end, a_end=a_end_l, loop_first=loop_first, coef_done=coef_done_l,
                b_end=b_end_l)


def cyc_per_mb(res, n):
    return res["end"] / n


def steady(res, n, skip=0.2):
    """Steady-state cycles/MB: slope of the bitstream completion times over
    the middle of the sequence (no fill/drain)."""
    b = res["b_end"]
    i0, i1 = int(n * skip), int(n * (1 - skip / 2)) - 1
    return (b[i1] - b[i0]) / (i1 - i0)


def periods(res):
    b = res["b_end"]
    return [y - x for x, y in zip(b, b[1:])]


# ---------------------------------------------------------------------------
# Data sets
# ---------------------------------------------------------------------------
def corpus_files():
    return sorted(glob.glob(str(STATS / "*_6b_qp*.json.gz")))


def window(mbs, mbw, rows):
    """`rows` MB rows from the middle of the frame (0: whole frame)."""
    if not rows:
        return mbs
    n_rows = len(mbs) // mbw
    r0 = max(0, n_rows // 2 - rows // 2)
    return mbs[r0 * mbw:(r0 + rows) * mbw]


def pool(files, rows):
    out = []
    for f in files:
        mbw, _, mbs = load_stats(f, rows)
        out.extend(mbs)
    return out


def constant_bits_seq(pl, target, n, rng, tol=0.06):
    """n MBs drawn from the pool with bits within +-tol of target (worst
    case: every MB that dense, nothing to average against)."""
    lo, hi = target * (1 - tol), target * (1 + tol) + 8
    cand = [m for m in pl if lo <= m["bits"] <= hi]
    if len(cand) < 20:
        cand = sorted(pl, key=lambda m: abs(m["bits"] - target))[:200]
    return [rng.choice(cand) for _ in range(n)]


def retype(mb, t):
    """An I4x4 MB of the corpus as an MB of another type: same residual
    blocks (the token load is what matters), header of the new type."""
    if t == "I4":
        return mb
    if t == "S":
        return MB("S", 0, 0, b"")
    if t == "I16":
        # 16 prev_intra4x4_pred_mode fields (~1-4 bits each) go; the DC block
        # is approximated by the first luma block
        hdr = max(8, mb["hdr"] - 24)
        bl = mb["blk"]
        blk = [("D",) + bl[0][1:]] + [("A",) + x[1:] for x in bl[:16]] + bl[16:]
        return MB("I16", mb["bits"], hdr, blk)
    hdr = 14            # P_L0_16x16: mb_skip_run 1, mb_type 1, mvd 2x~4, cbp ~3, qp_delta 1
    return MB("P", mb["bits"] - mb["hdr"] + hdr, hdr, mb.blob)


# ---------------------------------------------------------------------------
# Reports
# ---------------------------------------------------------------------------
def md_table(head, rows):
    out = ["| " + " | ".join(head) + " |",
           "|" + "|".join("---" if i == 0 else "---:" for i in range(len(head))) + "|"]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


A1_MEASURED = {   # A1 (06b-results.md): CLK2/MB over the 40-MB strip, back-pressure
    "crowd_q4": dict(bits=1690, clk2=1240),
    "crowd_q12": dict(bits=1044, clk2=922),
    "crowd_q24": dict(bits=312, clk2=868),
    "town_q28": dict(bits=329, clk2=867),
    "csgo_q28": dict(bits=161, clk2=867),
}


def report_validate(args):
    print("## Old core through the model (validation, CLK2)\n")
    rows = []
    for name, ref in A1_MEASURED.items():
        f = STATS / ("a1_%s.json.gz" % name)
        if not f.exists():
            f = Path(args.a1_dir) / ("%s.json.gz" % name)
        if not f.exists():
            continue
        mbw, _, mbs = load_stats(f)
        end, per, _ = old_core(mbs, mbw)
        meas = None
        a1j = f.parent / f.name.replace(".json.gz", ".periods.json")
        if a1j.exists():
            meas = json.load(open(a1j)).get("mb_periods")
        pipe_p = statistics.median(per)
        if meas:
            # meas[i]: period of MB i at the predictor; skip the row boundary
            idx = [i for i in range(min(len(meas), len(per))) if i % mbw not in (mbw - 1, 0)]
            dif = statistics.mean(abs(meas[i] - per[i]) for i in idx)
            mx = "%d / %d" % (max(meas[i] for i in idx), max(per[i] for i in idx))
        rows.append([name, ref["bits"], ref["clk2"], round(end / len(mbs)), pipe_p,
                     mx if meas else "-", ("%.1f" % dif) if meas else "-"])
    if rows:
        print("A1 strips (320x32, 40 MBs, 2 rows):\n")
        print(md_table(["strip", "bits/MB", "measured CLK2/MB", "model CLK2/MB",
                        "model median MB period", "max MB period meas / model (not at row ends)",
                        "per-MB period mean abs diff"], rows))
        print()
    rows = []
    errs = []
    for f in corpus_files():
        name = Path(f).name.replace(".json.gz", "")
        clip, q = name.rsplit("_qp", 1)
        rj = ROOT / "build/h264/runs" / clip / "results.json"
        if not rj.exists():
            continue
        r = next(x for x in json.load(open(rj))["hardh264"] if x["qp"] == int(q))
        mbw, _, mbs_w = load_stats(f, args.rows)
        end, per, _ = old_core(mbs_w, mbw)
        bits = sum(m["bits"] for m in mbs_w) / len(mbs_w)
        model = end / len(mbs_w)
        errs.append((model - r["clk2_per_mb_mean"]) / r["clk2_per_mb_mean"])
        rows.append([clip.replace("_6b", ""), q, round(r["bits_per_mb"]), round(bits),
                     round(r["clk2_per_mb_mean"]), round(model),
                     "%+.1f %%" % (100 * errs[-1])])
    if rows:
        print("1080p corpus (frame 0%s; measured: Verilator, 10 frames, incl. row-end drain):\n"
              % ("" if not args.rows else ", %d middle MB rows" % args.rows))
        print(md_table(["clip", "QP", "bits/MB (10 fr)", "bits/MB (model input)",
                        "measured CLK2/MB", "model CLK2/MB", "error"], rows))
        print("\nmean |error| %.1f %%, max |error| %.1f %%\n" % (
            100 * statistics.mean(abs(e) for e in errs), 100 * max(abs(e) for e in errs)))


def budget_rows(p, pl, rng, n=360):
    """Steady-state cycles/MB per MB type and stage at fixed bits/MB."""
    out = []
    for t, frame in (("I4", "I"), ("I16", "I"), ("P", "P"), ("S", "P")):
        for bits in ((0, 300, 700, 1100, 1700) if t != "S" else (0,)):
            seq = constant_bits_seq(pl, max(bits, 40), n, rng) if t != "S" else pl[:n]
            seq = [retype(m, t) for m in seq]
            if bits == 0 and t != "S":
                seq = [MB(m.t, m.hdr + 26, m.hdr, [(b[0], 0, 0, 1, [], 0, []) for b in m["blk"]])
                       for m in seq]
            types = [t] * n
            res = new_core(seq, 120, types, frame, p)
            s3 = steady(new_core(seq, 120, types, frame, dict(p, s3_only=True)), n)
            mean_bits = sum(m["bits"] for m in seq) / n
            an = analysis_cycles(t, frame, p)
            lp = Loop(p)
            firsts = [lp.mb(t, 0)[0] for _ in range(40)]
            loop_c = (firsts[-1] - firsts[10]) / 29
            st = steady(res, n)
            per = periods(res)[n // 5:]
            p95 = sorted(per)[int(0.95 * len(per))]
            out.append([t, frame, round(mean_bits), an, round(loop_c), round(s3), round(st), p95,
                        "%+d" % round(370 - st)])
    return out


def report_budget(args, p):
    rng = random.Random(1)
    pl = pool(corpus_files(), args.rows or 6)
    print("## Cycle budget per MB type (new core, 100 MHz; budget 408, target <= 370)\n")
    print("Steady state with every MB of the same type and bits/MB (MBs drawn from the corpus")
    print("within +-6 %% of the target); L = %d, order %s, %d coefficient slots.\n"
          % (p["L"], p["order"], p["coef_slots"]))
    rows = budget_rows(p, pl, rng)
    print(md_table(["MB type", "slice", "bits/MB", "S1 analysis", "S2 loop alone",
                    "S3 bitstream alone", "cycles/MB (pipeline, steady)", "p95 MB period",
                    "margin to 370"], rows))
    print()
    # sensitivity: loop latency and coefficient-buffer depth on real bursty content
    print("Sensitivity (I frames, real MB sequences, %d middle MB rows): steady cycles/MB / p99 MB period\n"
          % (args.rows or 4))
    srows = []
    for f in ("film_crowd_run_6b_qp16", "vhs_old_town_6b_qp20", "syn_noisy_6b_qp24", "game_minecraft_6b_qp12"):
        fp = STATS / (f + ".json.gz")
        if not fp.exists():
            continue
        mbw, _, mbs = load_stats(fp, args.rows or 4)
        r = [f.replace("_6b", ""), round(sum(m.bits for m in mbs) / len(mbs))]
        for L, slots in ((14, 2), (14, 4), (14, 8), (22, 4), (30, 4)):
            res = new_core(mbs, mbw, ["I4"] * len(mbs), "I", dict(p, L=L, coef_slots=slots))
            per = periods(res)
            r.append("%d / %d" % (round(steady(res, len(mbs))), sorted(per)[int(0.99 * len(per))]))
        srows.append(r)
    print(md_table(["stream", "bits/MB", "L 14, 2 slots", "L 14, 4 slots", "L 14, 8 slots",
                    "L 22, 4 slots", "L 30, 4 slots"], srows))
    print()
    return rows


def report_loop(args, p):
    print("## Transform loop alone: I4x4 MB period vs loop latency L and issue order\n")
    rows = []
    for L in (10, 14, 18, 22, 30, 44):
        r = [L]
        for order, m9 in (("serial", False), ("zorder", False), ("wavefront", False), ("wavefront", True)):
            q = dict(p, L=L, order=order, modes9=m9)
            lp = Loop(q)
            firsts = [lp.mb("I4", 0)[0] for _ in range(40)]
            r.append(round((firsts[-1] - firsts[10]) / 29))
        rows.append(r)
    print(md_table(["L", "serial (old style)", "z-order, true deps", "wavefront (V/H/DC)",
                    "wavefront, 9 modes"], rows))
    print()
    rows = []
    for t in ("I4", "I16", "P", "S"):
        lp = Loop(p)
        firsts = [lp.mb(t, 0)[0] for _ in range(40)]
        rows.append([t, round((firsts[-1] - firsts[10]) / 29)])
    print(md_table(["MB type (L = %d, %s)" % (p["L"], p["order"]), "loop MB period"], rows))
    print()


def report_sweep(args, p):
    rng = random.Random(2)
    pl = pool(corpus_files(), args.rows or 6)
    print("## Cycles/MB vs bits/MB (I4x4, every MB at that density; steady state)\n")
    cfgs = [
        ("R1b: h264_cavlc.v words", dict(p, scheme="r1b", r1_load=4)),
        ("h264_cavlc.v R1 words, R1 feed", dict(p, scheme="r1", r1_load=5)),
        ("A3: 4-wide CAVLC K=1 + token packer", dict(p, scheme="greedy", levels_per_token=1)),
        ("A3: K=2 levels/cycle, greedy words", dict(p, scheme="greedy", levels_per_token=2)),
        ("A3: K=4 levels/cycle", dict(p, scheme="greedy", levels_per_token=4)),
        ("2 x h264cavlc + token packer", dict(p, engine="h264cavlc2")),
        ("1 x h264cavlc + token packer", dict(p, engine="h264cavlc")),
        ("2 x h264cavlc + h264tobytes", dict(p, engine="h264cavlc2", packer="tobytes")),
        ("new CAVLC + h264tobytes", dict(p, packer="tobytes")),
    ]
    head = ["bits/MB"] + [c[0] for c in cfgs]
    rows = []
    res_1100 = {}
    for bits in (100, 300, 500, 700, 900, 1100, 1300, 1500, 1700, 2000):
        seq = constant_bits_seq(pl, bits, 300, rng)
        r = [bits]
        for name, q in cfgs:
            res = new_core(seq, 120, ["I4"] * len(seq), "I", q)
            st = steady(res, len(seq))
            r.append(round(st))
            if bits == 1100:
                res_1100[name] = st
        rows.append(r)
    print(md_table(head, rows))
    print()
    return res_1100


def report_corpus(args, p):
    print("## Corpus-like profiles (new core, whole sequence incl. fill/drain)\n")
    rows = []
    worst = 0
    files = corpus_files()
    for f in files:
        name = Path(f).name.replace(".json.gz", "").replace("_6b", "")
        mbw, _, mbs = load_stats(f, args.rows)
        n = len(mbs)
        bits = sum(m["bits"] for m in mbs) / n
        res = new_core(mbs, mbw, ["I4"] * n, "I", p)
        per = periods(res)
        mean = res["end"] / n
        st = steady(res, n)
        p99 = sorted(per)[int(0.99 * len(per))]
        # 1-row window: the worst MB row (rows complete in 120 MBs)
        b = res["b_end"]
        worst_row = max((b[min(i + mbw, n - 1)] - b[i]) / mbw for i in range(0, n - mbw, mbw)) if n > mbw else st
        worst = max(worst, worst_row) if bits <= 1100 else worst
        rows.append([name, round(bits), round(mean), round(st), round(worst_row), p99, max(m["bits"] for m in mbs)])
    print(md_table(["stream (I, frame 0)", "bits/MB", "cycles/MB (incl. frame overhead)",
                    "steady", "worst MB row", "p99 MB period", "max MB bits"], rows))
    print()
    return worst


def report_pframes(args, p):
    print("## P-frame profiles (synthetic: corpus residuals, retyped)\n")
    rng = random.Random(3)
    pl = pool(corpus_files(), args.rows or 6)
    rows = []
    profiles = [
        ("desktop (95 % skip)", dict(S=0.95, P=0.04, I4=0.01), 300),
        ("game (30 % skip)", dict(S=0.30, P=0.60, I4=0.07, I16=0.03), 700),
        ("film, high motion", dict(S=0.05, P=0.75, I4=0.15, I16=0.05), 1100),
        ("worst: all P_16x16", dict(P=1.0), 1100),
        ("worst: all intra in P", dict(I4=1.0), 1100),
    ]
    for me_ref in (8, 24):
        q = dict(p, me_ref=me_ref)
        for name, mix, bits in profiles:
            n = 600
            seq0 = constant_bits_seq(pl, bits, n, rng, tol=0.5)
            ks = list(mix)
            types = rng.choices(ks, weights=[mix[k] for k in ks], k=n)
            seq = [retype(m, t) for m, t in zip(seq0, types)]
            res = new_core(seq, 120, types, "P", q)
            coded = [m["bits"] for m in seq]
            st = steady(res, n)
            per = periods(res)[n // 5:]
            rows.append([name, me_ref, round(sum(coded) / n), round(analysis_cycles("P", "P", q)),
                         round(st), sorted(per)[int(0.95 * len(per))]])
    print(md_table(["profile", "ME refinement points", "bits/MB", "S1 analysis", "cycles/MB (steady)",
                    "p95 MB period"], rows))
    print()


def report_refstore(args, p):
    print("## Reference store traffic (1080p30, MB-tiled reference, 384 B/MB)\n")
    mbs = 8160
    w = mbs * 384
    r = mbs * 384
    bs = 240e6 / 8 / 30
    print(md_table(["per frame", "MB", "MB/s at 30 fps"], [
        ["recon write", "%.2f" % (w / 1e6), "%.0f" % (w * 30 / 1e6)],
        ["reference read (window refill, each MB once)", "%.2f" % (r / 1e6), "%.0f" % (r * 30 / 1e6)],
        ["NAL output at 240 Mb/s", "%.2f" % (bs / 1e6), "%.0f" % (bs * 30 / 1e6)],
        ["total", "%.2f" % ((w + r + bs) / 1e6), "%.0f" % ((w + r + bs) * 30 / 1e6)],
    ]))
    print("\nPer MB: 384 B read + 384 B write in <= 370 cycles = 2.1 B/cycle at 100 MHz.\n")


def frame_lag(cyc, T, frames=40):
    """Frames of cycles cyc[i % len] arriving every T cycles: the core
    starts frame i when it arrives (i T) and the previous frame is done, and
    cannot finish before its last MB has arrived. Returns the largest lag
    (end_i - (i+1) T) in frames; None if the lag keeps growing."""
    end = 0
    lags = []
    for i in range(frames):
        start = max(i * T, end)
        end = max(start + cyc[i % len(cyc)], (i + 1) * T)
        lags.append((end - (i + 1) * T) / T)
    half = len(lags) // 2
    if max(lags[half:]) > max(lags[:half]) + 1e-9:
        return None
    return max(lags)


def report_p60(args, p):
    """1080p60 check (D10): one core at 100 MHz, 240 Mb/s CBR, IDR every 10."""
    clk, fps, rate, gop, n_mb = 100e6, 60, 240e6, 10, 8160
    T = clk / fps
    avg = rate / fps / n_mb
    print("## 1080p60 check (one core, 100 MHz, %d Mb/s CBR, IDR every %d frames)\n"
          % (rate / 1e6, gop))
    print("Budget %.0f cycles/MB (%.0f cycles/frame); average %.0f bits/MB. I frame = r x P-frame bits,"
          % (T / n_mb, T, avg))
    print("GOP = 1 I + %d P at the CBR average. I frame: every MB I4x4 at the I-frame average (+-6 %%);"
          % (gop - 1))
    print("P frame: the film / all-P_16x16 mixes at the P-frame average. Frame cycles = steady x %d +"
          % n_mb)
    print("%d. *Input lag*: how far the core falls behind the source (frames) with the input frame in DDR;"
          % p["frame_overhead"])
    print("input frame buffers needed = 1 + ceil(lag).\n")
    rng = random.Random(4)
    pl = pool(corpus_files(), args.rows or 6)
    n = 360
    mixes = [("film, high motion", dict(S=0.05, P=0.75, I4=0.15, I16=0.05)),
             ("all P_16x16", dict(P=1.0))]
    rows = []
    for r in (3, 4, 5):
        pb = avg * gop / (r + gop - 1)
        ib = r * pb
        seq = constant_bits_seq(pl, ib, n, rng)
        st_i = steady(new_core(seq, 120, ["I4"] * n, "I", p), n)
        ci = st_i * n_mb + p["frame_overhead"]
        for me_ref in (8, 24):
            q = dict(p, me_ref=me_ref)
            for name, mix in mixes:
                seq0 = constant_bits_seq(pl, pb / (1 - mix.get("S", 0)), n, rng, tol=0.5)
                ks = list(mix)
                types = rng.choices(ks, weights=[mix[k] for k in ks], k=n)
                seqp = [retype(m, t) for m, t in zip(seq0, types)]
                st_p = steady(new_core(seqp, 120, types, "P", q), n)
                cp = st_p * n_mb + p["frame_overhead"]
                g = ci + (gop - 1) * cp
                lag = frame_lag([ci] + [cp] * (gop - 1), T)
                rows.append([r, round(ib), round(sum(m["bits"] for m in seqp) / n), me_ref, name,
                             round(st_i), round(st_p), "%.2f" % (ci / T), "%.2f" % (cp / T),
                             "%.2f" % (g / (gop * T)),
                             "grows" if lag is None else "%.2f" % lag,
                             "-" if lag is None else 1 + math.ceil(lag - 1e-9)])
    print(md_table(["r (I/P bits)", "I bits/MB", "P bits/MB", "ME refinement points", "P mix",
                    "I cycles/MB", "P cycles/MB", "I frame / T", "P frame / T", "GOP / 10 T",
                    "input lag (frames)", "input frame buffers"], rows))
    fb = n_mb * 384
    print("\nDDR traffic at 1080p60 (MB-tiled, 384 B/MB): input write + read %.0f MB/s, recon write"
          " + reference read %.0f MB/s, NAL %.0f MB/s, total %.0f MB/s.\n"
          % (2 * fb * fps / 1e6, 2 * fb * fps / 1e6, rate / 8 / 1e6, (4 * fb * fps + rate / 8) / 1e6))
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--section", default="all",
                    choices=["all", "validate", "loop", "budget", "sweep", "corpus", "pframes", "refstore", "p60"])
    ap.add_argument("--rows", type=int, default=4,
                    help="MB rows from the middle of each 1080p frame (0 = whole frame)")
    ap.add_argument("--a1-dir", default=os.environ.get("A1_DIR", str(STATS)),
                    help="directory with the A1 strip stats (NAME.json.gz)")
    ap.add_argument("-L", type=int, help="loop latency")
    ap.add_argument("--order", choices=["wavefront", "zorder", "serial"])
    ap.add_argument("--coef-slots", type=int)
    ap.add_argument("--engine", choices=["new", "h264cavlc", "h264cavlc2"])
    ap.add_argument("--packer", choices=["token", "tobytes"])
    ap.add_argument("-K", type=int, help="CAVLC levels per cycle (default 2)")
    ap.add_argument("--scheme", choices=["r1b", "r1", "greedy"],
                    help="CAVLC/header word scheme (default r1b = h264_cavlc.v; r1 = R1; greedy = A3)")
    a = ap.parse_args()
    p = dict(NEW)
    if a.L is not None:
        p["L"] = a.L
    if a.K is not None:
        p["levels_per_token"] = a.K
    if a.scheme == "r1":
        p["r1_load"] = 5            # R1's 4-row feed FIFO
    for k in ("order", "coef_slots", "engine", "packer", "scheme"):
        if getattr(a, k) is not None:
            p[k] = getattr(a, k)
    if not corpus_files():
        sys.exit("no per-MB stats in %s: see the docstring (mbstats.py)" % STATS)
    s = a.section
    if s in ("all", "validate"):
        report_validate(a)
    if s in ("all", "loop"):
        report_loop(a, p)
    if s in ("all", "budget"):
        report_budget(a, p)
    if s in ("all", "sweep"):
        report_sweep(a, p)
    if s in ("all", "corpus"):
        report_corpus(a, p)
    if s in ("all", "pframes"):
        report_pframes(a, p)
    if s in ("all", "refstore"):
        report_refstore(a, p)
    if s in ("all", "p60"):
        report_p60(a, p)
    import resource
    print("cycle_model: max RSS %.0f MB" % (resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024),
          file=sys.stderr)


if __name__ == "__main__":
    main()
