"""Reference store, MB-tiled frame memory and window cache model (Phase 6b
Track P, P1; docs/h264-pframes.md §P1, docs/h264-core.md §2, §4.2, D6/D7).

First stab, not yet run against the RTL or ffmpeg.

  * Tile layout (D7): MB k of a picture at base + 384 k: 256 B luma (16
    rows x 16 B, raster), 64 B Cb (8 x 8), 64 B Cr. 64-bit beats carry 8
    samples, leftmost sample in bits 7:0 (same convention as pix_data).
    The input frame buffers (D8) use the same layout.
  * AddrMap: ping-pong reference/reconstruction buffers and the input
    frame buffers, 4 KB aligned (so no 64-B AXI burst crosses 4 KB).
  * Memory: byte memory with "poison" (reading a tile never written is an
    error), MemModel: the §4.2 channels with random latency, <= 4
    outstanding reads, in-order data, random gaps (for benches to copy).
  * WindowCache: 3 MB-row slots of reference tiles (row r' in slot r' mod 3),
    with the refill legality rules and the S1 access window (rows r-1..r+1,
    columns c-2..c+2 for MB (c, r) with MV range +-32 x +-16). Picture-edge
    clamping (8.4.2.2: reference sample coordinates clipped to the picture)
    is provided by luma()/chroma() with clamp=True, for MC of out-of-picture
    MVs in phase 2; v1 ME never reads outside the picture (spec §1).
  * refill_order / first_user / last_user / check_schedule: the refill
    schedule and a just-in-time legality check.
  * luma_bank / chroma_bank: the BRAM bank mapping of spec §2 (24 + 12
    BRAM36), checked for conflict-free 4 x 24 px reads.

    python3 sim/h264/models/refstore.py     # self-test (seconds)
"""
import random

MB_BYTES = 384
LUMA_OFF, CB_OFF, CR_OFF = 0, 256, 320


# ---------------------------------------------------------------- tiles

def pack_mb(pic, mbx, mby):
    """384-B tile of MB (mbx, mby) of an intra.Pic-like picture (.y/.u/.v
    with .get(x, y))."""
    out = bytearray(MB_BYTES)
    for y in range(16):
        for x in range(16):
            out[LUMA_OFF + 16 * y + x] = pic.y.get(16 * mbx + x, 16 * mby + y)
    for off, pl in ((CB_OFF, pic.u), (CR_OFF, pic.v)):
        for y in range(8):
            for x in range(8):
                out[off + 8 * y + x] = pl.get(8 * mbx + x, 8 * mby + y)
    return bytes(out)


def unpack_mb(tile):
    """-> (luma 256, cb 64, cr 64), raster."""
    assert len(tile) == MB_BYTES
    return list(tile[0:256]), list(tile[256:320]), list(tile[320:384])


def beats(tile):
    """The 48 64-bit beats of a tile, in address order (little-endian)."""
    return [int.from_bytes(tile[8 * i:8 * i + 8], "little") for i in range(MB_BYTES // 8)]


# ---------------------------------------------------------------- address map

def _align(v, a=4096):
    return (v + a - 1) // a * a


class AddrMap:
    """The core's DDR buffers inside one PS-allocated region (Phase 7 picks
    `base`; the core only sees ref_base / rec_base per frame and the feeder
    the input buffer base). Layout: REF0, REF1, IN0, IN1, each one
    MB-tiled picture rounded up to 4 KB (1080p: 8,160 x 384 = 3,133,440 B,
    exactly 765 x 4 KB)."""

    def __init__(self, mbw, mbh, base=0, n_in=2):
        self.mbw, self.mbh = mbw, mbh
        self.frame = _align(MB_BYTES * mbw * mbh)
        self.base = base
        self.ref = [base, base + self.frame]
        self.inp = [base + (2 + i) * self.frame for i in range(n_in)]
        self.size = (2 + n_in) * self.frame

    def bases(self, frame_idx):
        """(ref_base, rec_base) for coded picture frame_idx (ping-pong; the
        PS swaps every picture, I or P, since every picture is a reference)."""
        return self.ref[(frame_idx + 1) & 1], self.ref[frame_idx & 1]

    def mb_addr(self, base, mbx, mby):
        return base + MB_BYTES * (mby * self.mbw + mbx)


class Memory:
    """Byte memory with per-tile poison: reading a 384-B tile that was never
    written (since the last poison()) raises."""

    def __init__(self, size):
        self.b = bytearray(size)
        self.written = set()

    def poison(self):
        self.written.clear()

    def write(self, addr, data):
        assert addr % 8 == 0 and len(data) % 8 == 0
        self.b[addr:addr + len(data)] = data
        for a in range(addr // MB_BYTES, (addr + len(data) - 1) // MB_BYTES + 1):
            self.written.add(a)

    def read(self, addr, n):
        assert addr % 8 == 0 and n % 8 == 0
        for a in range(addr // MB_BYTES, (addr + n - 1) // MB_BYTES + 1):
            assert a in self.written, "read of unwritten tile at %#x" % (a * MB_BYTES)
        return bytes(self.b[addr:addr + n])


class MemModel:
    """§4.2 channels, cycle-stepped. Read: rd_request(addr, len) (len = beats
    - 1) accepted iff < max_out outstanding and a random ready; data returns
    in request order after a random latency, with random rd_valid gaps.
    Write: wr_request + wr_beat(data) per beat; committed at the last beat.
    Only the behaviour benches need; a bench drives step() once per cycle."""

    def __init__(self, mem, seed=1, lat=(10, 60), gap=0.2, max_out=4, req_ready=0.8):
        self.mem, self.r = mem, random.Random(seed)
        self.lat, self.gap, self.max_out, self.req_ready = lat, gap, max_out, req_ready
        self.cycle = 0
        self.rq = []                        # [ready_cycle, beats list, idx]
        self.wq = None                      # [addr, n, buf]

    def rd_request(self, addr, length):
        if len(self.rq) >= self.max_out or self.r.random() > self.req_ready:
            return False
        data = self.mem.read(addr, 8 * (length + 1))
        bl = [int.from_bytes(data[8 * i:8 * i + 8], "little") for i in range(length + 1)]
        self.rq.append([self.cycle + self.r.randint(*self.lat), bl, 0])
        return True

    def rd_beat(self):
        """This cycle's read beat: (data, last) or None (rd_valid low)."""
        if not self.rq or self.cycle < self.rq[0][0] or self.r.random() < self.gap:
            return None
        q = self.rq[0]
        d = q[1][q[2]]
        q[2] += 1
        last = q[2] == len(q[1])
        if last:
            self.rq.pop(0)
        return d, last

    def wr_request(self, addr, length):
        if self.wq is not None or self.r.random() > self.req_ready:
            return False
        self.wq = [addr, length + 1, bytearray()]
        return True

    def wr_beat(self, data):
        """Offer one write beat; returns True if accepted (wr_ready)."""
        assert self.wq is not None, "write data before request"
        if self.r.random() < self.gap:
            return False
        self.wq[2] += int(data).to_bytes(8, "little")
        if len(self.wq[2]) == 8 * self.wq[1]:
            self.mem.write(self.wq[0], bytes(self.wq[2]))
            self.wq = None
        return True

    def step(self):
        self.cycle += 1


# ---------------------------------------------------------------- window schedule

def first_user(c, r, mbw, mbh):
    """First S1 MB (raster) that may read reference tile (c, r)."""
    return max(r - 1, 0) * mbw + max(c - 2, 0)


def last_user(c, r, mbw, mbh):
    """Last S1 MB that may read reference tile (c, r)."""
    return min(r + 1, mbh - 1) * mbw + min(c + 2, mbw - 1)


def refill_order(mbw, mbh):
    """Tiles in refill order: rows 0 and 1 column-interleaved (both are
    needed from MB (0, 0) on), then rows 2.. in raster order. first_user
    is non-decreasing along the order, so one pointer suffices."""
    out = []
    for c in range(mbw):
        out.append((c, 0))
        if mbh > 1:
            out.append((c, 1))
    for r in range(2, mbh):
        for c in range(mbw):
            out.append((c, r))
    return out


def check_schedule(mbw, mbh, lead=4):
    """Just-in-time legality of refill_order with S1 strictly sequential:
    before S1 starts MB n, every tile with first_user <= n must have been
    written; the refill runs up to `lead` tiles further ahead, but a tile
    (c, r >= 3) may only overwrite (c, r - 3) once S1 has finished
    last_user(c, r - 3) (otherwise the refill stalls, which is legal).
    Asserts that S1 never waits forever; returns the max lead reached."""
    import bisect
    order = refill_order(mbw, mbh)
    assert sorted(order) == sorted((c, r) for r in range(mbh) for c in range(mbw))
    fu = [first_user(c, r, mbw, mbh) for c, r in order]
    assert fu == sorted(fu)
    k, maxahead = 0, 0
    for n in range(mbw * mbh):
        need = bisect.bisect_right(fu, n)   # tiles S1 needs before MB n
        target = min(len(order), need + lead)
        while k < target:
            c, r = order[k]
            if r >= 3 and last_user(c, r - 3, mbw, mbh) > n - 1:
                break                       # slot still in use: the refill waits
            k += 1
        assert k >= need, ("S1 MB %d would wait forever" % n, mbw, mbh)
        maxahead = max(maxahead, k - need)
    return maxahead


# ---------------------------------------------------------------- window cache

class WindowCache:
    """Reference window: 3 slots of one MB row each (luma + chroma tiles).
    fill() checks the overwrite rule against S1 progress; the read
    functions check the access window of the MB being analysed."""

    def __init__(self, mbw, mbh):
        self.mbw, self.mbh = mbw, mbh
        self.slot = [[None] * mbw for _ in range(3)]    # (r, luma, cb, cr)
        self.s1_finished = -1               # last S1 MB finished
        self.cur = None                     # (mbx, mby) being analysed
        self.reads = 0

    def fill(self, c, r, tile):
        s = self.slot[r % 3]
        old = s[c]
        if old is not None and old[0] != r:
            assert last_user(c, old[0], self.mbw, self.mbh) <= self.s1_finished, \
                ("refill overwrites a tile still in use", (c, r), old[0], self.s1_finished)
        s[c] = (r,) + unpack_mb(tile)

    def begin(self, mbx, mby):
        n = mby * self.mbw + mbx
        assert n == self.s1_finished + 1
        for dr in (-1, 0, 1):
            for dc in range(-2, 3):
                c, r = mbx + dc, mby + dr
                if 0 <= c < self.mbw and 0 <= r < self.mbh:
                    t = self.slot[r % 3][c]
                    assert t is not None and t[0] == r, ("window tile missing", (c, r), (mbx, mby))
        self.cur = (mbx, mby)

    def end(self):
        mbx, mby = self.cur
        self.s1_finished = mby * self.mbw + mbx
        self.cur = None

    def _tile(self, c, r):
        mbx, mby = self.cur
        assert abs(c - mbx) <= 2 and abs(r - mby) <= 1, ("outside the window", (c, r), self.cur)
        t = self.slot[r % 3][c]
        assert t is not None and t[0] == r
        return t

    def luma(self, x, y, clamp=False):
        W, H = 16 * self.mbw, 16 * self.mbh
        if clamp:
            x = min(max(x, 0), W - 1)
            y = min(max(y, 0), H - 1)
        assert 0 <= x < W and 0 <= y < H, ("luma outside the picture", x, y)
        self.reads += 1
        return self._tile(x >> 4, y >> 4)[1][16 * (y & 15) + (x & 15)]

    def chroma(self, comp, x, y, clamp=False):
        W, H = 8 * self.mbw, 8 * self.mbh
        if clamp:
            x = min(max(x, 0), W - 1)
            y = min(max(y, 0), H - 1)
        assert 0 <= x < W and 0 <= y < H, ("chroma outside the picture", x, y)
        return self._tile(x >> 3, y >> 3)[2 + comp][8 * (y & 7) + (x & 7)]

    def block16(self, x0, y0, clamp=False):
        return [self.luma(x0 + i, y0 + j, clamp) for j in range(16) for i in range(16)]


def window_from_picture(ref, mbw, mbh):
    """A WindowCache plus a driver that fills it from picture `ref` just in
    time (refill_order, before each MB). Returns (cache, begin(mbx, mby))."""
    wc = WindowCache(mbw, mbh)
    order = refill_order(mbw, mbh)
    st = {"k": 0}

    def begin(mbx, mby):
        n = mby * mbw + mbx
        while st["k"] < len(order) and first_user(*order[st["k"]], mbw, mbh) <= n:
            c, r = order[st["k"]]
            wc.fill(c, r, pack_mb(ref, c, r))
            st["k"] += 1
        wc.begin(mbx, mby)
    return wc, begin


# ---------------------------------------------------------------- BRAM bank mapping (spec §2)

def luma_bank(line, x, mbw):
    """Luma window: 4 row banks (line mod 4) x 3 column banks (8-px word mod
    3), each 64 bit deep enough for 12 lines x ceil(2 mbw / 3) words
    (1080p: 960 <= 1,024 = 2 BRAM36 at 64 bit). -> (rowbank, colbank, addr)."""
    w = x >> 3
    wpl = (2 * mbw + 2) // 3
    return line & 3, w % 3, ((line % 48) >> 2) * wpl + w // 3


def chroma_bank(comp, line, x, mbw):
    """Chroma window: 2 components x 2 column banks (8-px word mod 2),
    24 lines x ceil(mbw / 2) words each (1080p: 1,440 x 64 bit -> 3 BRAM36;
    12 in all, D6). One 8-px line of one component per cycle, any x offset
    (two words); 9 lines x 9 px for bilinear in phase 2 fit the same way."""
    w = x >> 3
    return comp, w & 1, (line % 24) * ((mbw + 1) // 2) + (w >> 1)


# ---------------------------------------------------------------- self-test

def _selftest():
    import sys
    from pathlib import Path
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import intra

    r = random.Random(3)
    # schedule legality, tiny and 1080p sizes (counters only)
    for mbw, mbh in [(1, 1), (1, 3), (2, 2), (3, 2), (2, 5), (4, 4), (5, 3), (6, 4), (120, 68)]:
        check_schedule(mbw, mbh)
    # tiles, memory, address map
    mbw, mbh = 3, 2
    pic = intra.Pic(mbw, mbh, [r.randrange(256) for _ in range(256 * mbw * mbh)],
                    [r.randrange(256) for _ in range(64 * mbw * mbh)],
                    [r.randrange(256) for _ in range(64 * mbw * mbh)])
    am = AddrMap(mbw, mbh)
    assert all(b % 4096 == 0 for b in am.ref + am.inp)
    assert AddrMap(120, 68).frame == 3133440
    mem = Memory(am.size)
    rb, wb = am.bases(1)
    assert (rb, wb) == (am.ref[0], am.ref[1])
    for y in range(mbh):
        for x in range(mbw):
            mem.write(am.mb_addr(rb, x, y), pack_mb(pic, x, y))
    try:
        mem.read(am.mb_addr(wb, 0, 0), 8)
        raise RuntimeError("poison not detected")
    except AssertionError:
        pass
    # MemModel: request/return in order under random gaps
    mm = MemModel(mem, seed=5)
    want = [beats(pack_mb(pic, x, y)) for y in range(mbh) for x in range(mbw)]
    got, cur, nreq, guard = [], [], 0, 0
    while len(got) < len(want):
        if nreq < len(want) and mm.rd_request(am.mb_addr(rb, nreq % mbw, nreq // mbw), 47):
            nreq += 1
        b = mm.rd_beat()
        if b:
            cur.append(b[0])
            if b[1]:
                got.append(cur)
                cur = []
        mm.step()
        guard += 1
        assert guard < 100000
    assert got == want
    while not mm.wr_request(am.mb_addr(wb, 1, 1), 47):
        mm.step()
    for d in beats(pack_mb(pic, 2, 0)):
        while not mm.wr_beat(d):
            mm.step()
    assert mem.read(am.mb_addr(wb, 1, 1), MB_BYTES) == pack_mb(pic, 2, 0)
    # window cache: just-in-time fill, every in-window luma/chroma read, clamping
    wc, begin = window_from_picture(pic, mbw, mbh)
    for n in range(mbw * mbh):
        mbx, mby = n % mbw, n // mbw
        begin(mbx, mby)
        for y in range(max(0, 16 * mby - 16), min(16 * mbh, 16 * mby + 32)):
            for x in range(max(0, 16 * mbx - 32), min(16 * mbw, 16 * mbx + 48)):
                assert wc.luma(x, y) == pic.y.get(x, y)
        assert wc.luma(-5, -3, clamp=True) == pic.y.get(0, 0)
        assert wc.chroma(1, 8 * mbx + 3, 8 * mby + 2) == pic.v.get(8 * mbx + 3, 8 * mby + 2)
        wc.end()
    # bank mapping: a 4-line x 24-px read touches 12 distinct banks, one word each
    for line in range(0, 48):
        for x in range(0, 16 * 120 - 24, 8):
            banks = {luma_bank(line + j, x + 8 * i, 120)[:2] for j in range(4) for i in range(3)}
            assert len(banks) == 12
    assert max(luma_bank(l, x, 120)[2] for l in range(48) for x in range(0, 1920, 8)) < 1024
    assert max(chroma_bank(0, l, x, 120)[2] for l in range(24) for x in range(0, 960, 8)) < 1536
    print("refstore self-test ok")


if __name__ == "__main__":
    _selftest()
