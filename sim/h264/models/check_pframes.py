#!/usr/bin/env python3
"""P-frame model streams decoded by ffmpeg (Phase 6b Track P, P5;
docs/h264-pframes.md "Test plan" / "P5").

Synthetic sequences with known motion are coded by the P-frame models:
I pictures by me.encode_i_frame, P pictures by me.encode_p_frame (ME, P/intra
decision, S2 model) or, for the targeted MV-prediction streams, by forced
per-MB decisions (random intra / P16 / zero-residual skip records built here,
predicted and reconstructed with the same S2 model functions).

The P slices are written the way the hardware writes them: S3 takes the mvd
and the "MV == skip MV" flag from S1's record (me.PDecision.mvp/.is_skip_mv,
i.e. from mvpred), not from bitstream.Picture. So an mvpred/MvContext bug
gives a stream whose decoded MVs differ from the model's, which shows up as
a pixel mismatch. (The bytes are also compared with bitstream.slice_rbsp's,
which derives mvd/skip itself; they must be identical.)

Per case: SPS/PPS from `h264hdr.py W H --num-ref-frames 1 --deblocking-off`
(W x H may be cropped), IDR every 10 pictures, then
  * `ffmpeg -v error -xerror -err_detect explode` prints nothing, exits 0;
  * ffprobe: right frame count, pict_type and key_frame per frame;
  * every decoded frame == the model reconstruction (cropped) byte for byte;
  * recon.py (independent decoder model, own reference chain) == the model.
MV-prediction rule coverage (mvpred's tracker plus finer labels kept here)
is collected over the coded P16 and P_Skip MBs of streams that passed.

    check_pframes.py [--group me|rules|long|all] [--only SUBSTR] [--quick]
                     [--keep DIR] [--model-dir DIR] [--seed N] [--cov-file F]

--model-dir puts a directory with (mutated) copies of me.py/mvpred.py first
on the import path: used to show the check catches model bugs.
"""
import argparse
import random
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SIM = HERE.parents[1]
sys.path.insert(0, str(HERE))
if "--model-dir" in sys.argv:                       # before importing the models
    sys.path.insert(0, str(Path(sys.argv[sys.argv.index("--model-dir") + 1]).resolve()))
    import mvpred  # noqa: E402,F401  first, while the model dir leads sys.path (intra.py prepends HERE)
    import me  # noqa: E402,F401

import bitstream as bs  # noqa: E402
from bitstream import I4, I16, P16, PSKIP  # noqa: E402
import intra  # noqa: E402
import me  # noqa: E402
import mvpred  # noqa: E402
import recon  # noqa: E402

H264HDR = SIM / "hardh264" / "h264hdr.py"
IDR_INTERVAL = 10


# ---------------------------------------------------------------- content

class World:
    """Toroidal texture: luma W x H, chroma W/2 x H/2 (intra.synth_picture)."""

    def __init__(self, r, W, H, kind="mixed"):
        p = intra.synth_picture(r, (W + 15) // 16, (H + 15) // 16, kind)
        self.p = p

    def sample(self, plane, x, y):
        pl = (self.p.y, self.p.u, self.p.v)[plane]
        return pl.p[(y % pl.h) * pl.w + (x % pl.w)]


class Sprite:
    def __init__(self, r, w, h):
        self.w, self.h = w, h
        c0, gx, gy = r.randint(30, 225), r.uniform(-6, 6), r.uniform(-6, 6)
        self.y = [intra.clip1(int(c0 + gx * x + gy * y + r.randint(-20, 20))) for y in range(h) for x in range(w)]
        self.u = [r.randint(0, 255)] * ((w // 2) * (h // 2))
        self.v = [intra.clip1(int(128 + 4 * (x - y))) for y in range(h // 2) for x in range(w // 2)]


def view(world, mbw, mbh, ox, oy, sprites=(), noise=0, r=None):
    """Picture = world at offset (ox, oy) (luma pel), sprites [(Sprite, x, y)]
    pasted on top, plus +-noise."""
    out = intra.Pic(mbw, mbh)
    for k, (pl, s) in enumerate(((out.y, 1), (out.u, 2), (out.v, 2))):
        wp = (world.p.y, world.p.u, world.p.v)[k]
        cx, cy = ox // s, oy // s
        pl.p = [wp.p[((y + cy) % wp.h) * wp.w + (x + cx) % wp.w] for y in range(pl.h) for x in range(pl.w)]
        for sp, sx, sy in sprites:
            sw, sh = sp.w // s, sp.h // s
            data = (sp.y, sp.u, sp.v)[k]
            for y in range(sh):
                Y = sy // s + y
                if 0 <= Y < pl.h:
                    for x in range(sw):
                        X = sx // s + x
                        if 0 <= X < pl.w:
                            pl.p[Y * pl.w + X] = data[y * sw + x]
        if noise:
            pl.p = [intra.clip1(v + r.randint(-noise, noise)) for v in pl.p]
    return out


def bounce(p, v, lo, hi):
    """Position p + v reflected into [lo, hi]."""
    p += v
    if p < lo or p > hi:
        v = -v
        p = max(lo, min(hi, p))
    return p, v


def content(kind, r, mbw, mbh, n, **kw):
    """Generator of n source pictures (intra.Pic) with known motion."""
    W, H = 16 * mbw + 64, 16 * mbh + 64
    if kind == "noise":
        for _ in range(n):
            yield intra.synth_picture(r, mbw, mbh, "noise")
        return
    w0 = World(r, W, H)
    vx, vy = kw.get("v", (0, 0))
    if kind in ("static", "noisy_static"):
        for _ in range(n):
            yield view(w0, mbw, mbh, 0, 0, noise=kw.get("noise", 0), r=r)
    elif kind == "pan":                                  # global translation by v per picture
        for i in range(n):
            yield view(w0, mbw, mbh, -i * vx, -i * vy)    # content moves by +v
    elif kind == "object":                               # static background, moving sprites
        sps = []
        for k in range(kw.get("objects", 2)):
            sw, sh = r.choice((8, 12, 16, 20)), r.choice((8, 12, 16))
            sw, sh = min(sw, 16 * mbw - 2), min(sh, 16 * mbh - 2)
            sw, sh = sw - sw % 2, sh - sh % 2
            v = kw.get("v", (r.choice((-3, -2, -1, 1, 2, 3, 4)), r.choice((-2, -1, 1, 2, 3))))
            sps.append([Sprite(r, sw, sh), r.randrange(16 * mbw - sw + 1), r.randrange(16 * mbh - sh + 1),
                        v[0] if k == 0 else -v[1], v[1] if k == 0 else v[0]])
        for i in range(n):
            yield view(w0, mbw, mbh, 0, 0, [(s[0], s[1], s[2]) for s in sps])
            for s in sps:
                s[1], s[3] = bounce(s[1], s[3], 0, 16 * mbw - s[0].w)
                s[2], s[4] = bounce(s[2], s[4], 0, 16 * mbh - s[0].h)
    elif kind == "cuts":                                 # cuts at 4 and 13 (non-IDR P pictures)
        w1, w2 = World(r, W, H), World(r, W, H, "noisy")
        for i in range(n):
            if i < 4:
                yield view(w0, mbw, mbh, 0, 0)
            elif i < 13:
                yield view(w1, mbw, mbh, -2 * (i - 4), 0)
            else:
                yield view(w2, mbw, mbh, i - 13, -(i - 13))
    elif kind == "mixed":                                # long run: segments of everything
        segs = kw["segments"]
        ox = oy = 0
        sp = Sprite(r, 12, 12)
        sx, sy, svx, svy = 4, 4, 3, 2
        w = w0
        for i in range(n):
            mode, v = segs[(i // kw.get("seglen", 25)) % len(segs)]
            if i and i % kw.get("seglen", 25) == 0 and mode == "cut":
                w = World(r, W, H, r.choice(("mixed", "noisy")))
            if mode in ("pan", "cut"):
                ox, oy = ox - v[0], oy - v[1]
            spr = [(sp, sx, sy)] if mode in ("object", "cut") else []
            yield view(w, mbw, mbh, ox, oy, spr, noise=1 if mode == "pan" else 0, r=r)
            sx, svx = bounce(sx, svx, 0, 16 * mbw - 12)
            sy, svy = bounce(sy, svy, 0, 16 * mbh - 12)
    else:
        raise ValueError(kind)


# ---------------------------------------------------------------- model encoder

class RecMvContext(mvpred.MvContext):
    """MvContext that logs the neighbours handed out per MB (coverage)."""

    def start_frame(self):
        super().start_frame()
        self.log = []

    def begin(self, mbx, mby):
        nbs = super().begin(mbx, mby)
        self.log.append(nbs)
        return nbs


def pred_into(ref, rec, mbx, mby, mvq):
    """Inter prediction (as me.encode_p_mb_s2) written to rec: a zero-residual MB."""
    x0, y0 = 16 * mbx, 16 * mby
    mx, my = me.q2i(mvq)
    W, H = ref.y.w, ref.y.h
    for y in range(16):
        for x in range(16):
            rec.y.put(x0 + x, y0 + y, ref.y.get(min(max(x0 + x + mx, 0), W - 1), min(max(y0 + y + my, 0), H - 1)))
    for k, rp in enumerate((rec.u, rec.v)):
        cp = me.chroma_pred(ref, k, mbx, mby, mvq)
        for i in range(64):
            rp.put(8 * mbx + (i & 7), 8 * mby + (i >> 3), cp[i])


def encode_p_forced(src, ref, qp, mvctx, colmv, chooser):
    """A P picture from forced per-MB decisions: chooser(mbx, mby, mvp, skip)
    -> ('intra',) | ('skip',) | ('p16', mv quarter-pel). 'skip' is a P16 record
    with the skip MV and no residual (always coded P_Skip)."""
    mbw, mbh = src.mbw, src.mbh
    rec = intra.Pic(mbw, mbh)
    mvctx.start_frame()
    mbs, decs = [], {}
    for mby in range(mbh):
        for mbx in range(mbw):
            n = mby * mbw + mbx
            a, b, c, d = mvctx.begin(mbx, mby)
            colmv.read(n)
            mvp, sk = mvpred.mvp16(a, b, c, d), mvpred.skip_mv(a, b, c, d)
            ch = chooser(mbx, mby, mvp, sk)
            dec = me.PDecision(P16, mvp=mvp, skip_mv=sk)
            if ch[0] == "intra":
                dec.intra = intra.decide_mb(src, rec, mbx, mby, qp, decs.get((mbx - 1, mby)), decs.get((mbx, mby - 1)))
                dec.kind = dec.intra.kind
                mb = intra.mb_record(intra.encode_mb_s2(src, rec, mbx, mby, dec.intra, qp))
            elif ch[0] == "skip":
                dec.mv = tuple(sk)
                mb = bs.MB(P16, mv=tuple(sk))
                pred_into(ref, rec, mbx, mby, sk)
            else:
                dec.mv = tuple(ch[1])
                mb = me.encode_p_mb_s2(src, ref, rec, mbx, mby, dec.mv, qp)
            inter = dec.kind == P16
            if inter:
                dec.is_skip_mv = dec.mv == tuple(sk)
            decs[(mbx, mby)] = dec
            mvctx.end(inter, dec.mv)
            colmv.write(n, inter, dec.mv)
            mbs.append(mb)
    return mbs, rec, decs


def forced_chooser(r, mix):
    p_intra, p_skip = mix

    def ch(mbx, mby, mvp, sk):
        x = r.random()
        if x < p_intra:
            return ("intra",)
        if x < p_intra + p_skip:
            return ("skip",)
        y = r.random()
        if y < 0.3:
            return ("p16", (0, 0))
        if y < 0.45:
            return ("p16", tuple(mvp))
        if y < 0.55:
            return ("p16", tuple(sk))
        if y < 0.9:
            return ("p16", (4 * r.choice((-2, -1, 1, 2, 4)), 4 * r.choice((-2, 0, 1, 2))))
        return ("p16", (4 * r.randint(-20, 20), 4 * r.randint(-12, 12)))
    return ch


# ---------------------------------------------------------------- S3 as the hardware drives it

class S1Picture(bs.Picture):
    """bitstream.Picture whose mvp comes from S1's record (mvpred), counting
    disagreements with bitstream.Picture's own derivation."""

    def __init__(self, mbw, mbh, decs):
        super().__init__(mbw, mbh)
        self.decs = decs
        self.disagree = []

    def mvp(self, mbx, mby):
        d = self.decs[(mbx, mby)]
        own = bs.Picture.mvp(self, mbx, mby)
        if tuple(d.mvp) != tuple(own):
            self.disagree.append(("mvp", mbx, mby, d.mvp, own))
        return tuple(d.mvp)


def p_slice_nal(fp, mbs, decs, blocks=None):
    """7.3.4 for a P slice, with mvd and the skip decision taken from the
    S1 decisions. Returns (nal bytes, mbinfo, disagreements)."""
    w = bs.BitWriter()
    bs.slice_header(w, fp)
    pic = S1Picture(fp.mbw, fp.mbh, decs)
    run, mbinfo = 0, []
    for addr, mb in enumerate(mbs):
        mbx, mby = addr % fp.mbw, addr // fp.mbw
        d = decs[(mbx, mby)]
        if mb.kind == P16:
            own = bs.Picture.skip_mv(pic, mbx, mby)
            if tuple(d.skip_mv) != tuple(own):
                pic.disagree.append(("skip_mv", mbx, mby, d.skip_mv, own))
        if mb.kind == P16 and mb.cbp() == 0 and d.is_skip_mv:
            run += 1
            ctx = bs.Ctx(kind=PSKIP, mv=tuple(mb.mv), ref=0)
            pic.ctx[(mbx, mby)] = ctx
            mbinfo.append((PSKIP, ctx))
            continue
        w.ue(run)
        run = 0
        ctx = bs.write_mb(w, pic, fp, mbx, mby, mb, mb, blocks)
        pic.ctx[(mbx, mby)] = ctx
        mbinfo.append((mb.kind, ctx))
    if run:
        w.ue(run)
    w.trailing()
    return bs.nal(1, w.rbsp()), mbinfo, pic.disagree


# ---------------------------------------------------------------- coverage

def pos_class(mbx, mby, mbw, mbh):
    out = set()
    if mby == 0:
        out.add("top")
    if mbx == 0:
        out.add("left")
    if mbx == mbw - 1:
        out.add("right")
    if mby == mbh - 1:
        out.add("bottom")
    if len(out & {"top", "left"}) == 2 or len(out & {"top", "right"}) == 2:
        out.add("corner")
    return out or {"inner"}


def coverage(cov, nbs, coded, mbx, mby, mbw, mbh):
    """Labels for one coded P16 / P_Skip MB (what the decoder exercises)."""
    a, b, c, d = nbs
    pre = "P16" if coded == P16 else "SKIP"
    rules = set()
    if coded == P16:
        mvpred.mvp16(a, b, c, d, rules)
    else:
        mvpred.skip_mv(a, b, c, d, rules)
        if not a.avail:
            rules.add("skip0-unavail-A")
        elif not b.avail:
            rules.add("skip0-unavail-B")
        elif a.ref == 0 and a.mv == (0, 0):
            rules.add("skip0-zero-A")
        elif b.ref == 0 and b.mv == (0, 0):
            rules.add("skip0-zero-B")
        elif a.ref == 0 and a.mv != (0, 0) and b.ref == 0 and b.mv != (0, 0):
            rules.add("skip-mvp-AB-inter-nonzero")
    uses_mvp = coded == P16 or "skip-mvp" in rules
    if uses_mvp:
        cc = c if c.avail else d
        if not c.avail:
            rules.add("C->D:D-" + ("unavail" if not d.avail else "intra" if d.ref < 0 else "inter"))
        for name, n in (("A", a), ("B", b), ("C'", cc)):
            if n.avail and n.ref < 0:
                rules.add("intra-" + name)
    for p in pos_class(mbx, mby, mbw, mbh):
        rules.add("pos-" + p)
    for r_ in rules:
        k = pre + "/" + r_
        cov[k] = cov.get(k, 0) + 1


REQUIRED = [
    # 8.4.1.3 / 8.4.1.3.2 for coded P_L0_16x16
    "P16/C->D", "P16/C->D:D-inter", "P16/C->D:D-intra", "P16/C->D:D-unavail", "P16/BC->A",
    "P16/single-A", "P16/single-B", "P16/single-C", "P16/median", "P16/median-none",
    "P16/intra-A", "P16/intra-B", "P16/intra-C'",
    # 8.4.1.1 for coded P_Skip: each zero condition, and the mvp path
    "SKIP/skip0-unavail-A", "SKIP/skip0-unavail-B", "SKIP/skip0-zero-A", "SKIP/skip0-zero-B",
    "SKIP/skip-mvp", "SKIP/skip-mvp-AB-inter-nonzero", "SKIP/C->D", "SKIP/single-A", "SKIP/single-B",
    "SKIP/single-C", "SKIP/median", "SKIP/intra-A", "SKIP/intra-B",
    # picture-edge MBs
    "P16/pos-top", "P16/pos-left", "P16/pos-right", "P16/pos-bottom", "P16/pos-corner",
    "SKIP/pos-top", "SKIP/pos-left", "SKIP/pos-right", "SKIP/pos-bottom", "SKIP/pos-corner",
    # slice level (counted in run_case)
    "slice/trailing-skip-run", "slice/all-skip", "slice/mbw1", "slice/mbh1",
]


# ---------------------------------------------------------------- one case

def headers(W, H):
    p = subprocess.run([sys.executable, str(H264HDR), str(W), str(H), "--num-ref-frames", "1",
                        "--deblocking-off"], capture_output=True, check=True)
    return p.stdout


def to_recon_frame(pic):
    f = recon.Frame(pic.mbw, pic.mbh)
    f.y.p, f.u.p, f.v.p = list(pic.y.p), list(pic.u.p), list(pic.v.p)
    return f


def crop_yuv(pic, W, H):
    out = bytearray()
    for pl, w, h in ((pic.y, W, H), (pic.u, W // 2, H // 2), (pic.v, W // 2, H // 2)):
        for y in range(h):
            out += bytes(pl.p[y * pl.w:y * pl.w + w])
    return bytes(out)


def run_case(case, keep, cov):
    """case: dict(name, W, H, n, qp, content kind + kw, mode 'me'|'forced',
    me params). Returns a result dict."""
    t0 = time.process_time()
    W, H, n, qp = case["W"], case["H"], case["n"], case["qp"]
    mbw, mbh = (W + 15) // 16, (H + 15) // 16
    r = random.Random(case["seed"])
    data = bytearray(headers(W, H))
    mvctx, colmv = RecMvContext(mbw, mbh), mvpred.ColMvStore(mbw * mbh)
    p = case.get("p", me.MeParams())
    chooser = forced_chooser(r, case.get("mix", (0.2, 0.3))) if case["mode"] == "forced" else None
    want, types = [], []
    ref = ref_r = None
    frame_num = idr_id = 0
    st = {"I": [0, 0], "P": [0, 0], PSKIP: 0, P16: 0, I4: 0, I16: 0, "forced_skip": 0}
    msgs, local_cov = [], {}
    for i, src in enumerate(content(case["kind"], r, mbw, mbh, n, **case.get("kw", {}))):
        idr = i % IDR_INTERVAL == 0
        if idr:
            frame_num = 0
        stype = "I" if idr else "P"
        fp = bs.FrameParams(mbw, mbh, stype, idr, frame_num, idr_id, qp)
        if idr:
            idr_id = (idr_id + 1) & 0xFFFF
            mbs, rec = me.encode_i_frame(src, qp, mvctx, colmv)
            mbinfo = []
            nal = bs.slice_nal(fp, mbs, mbinfo=mbinfo)
        else:
            if chooser:
                mbs, rec, decs = encode_p_forced(src, ref, qp, mvctx, colmv, chooser)
            else:
                mbs, rec, decs = me.encode_p_frame(src, ref, qp, mvctx, colmv, p)
            nal, mbinfo, dis = p_slice_nal(fp, mbs, decs)
            if dis:
                msgs.append(f"frame {i}: {len(dis)} mvpred != bitstream.Picture, first {dis[0]}")
            if nal != bs.slice_nal(fp, mbs):
                msgs.append(f"frame {i}: S1-driven slice != bitstream.slice_nal bytes")
            coded = [k for k, _ in mbinfo]
            for addr, k in enumerate(coded):
                st[k] += 1
                if k in (P16, PSKIP):
                    coverage(local_cov, mvctx.log[addr], k, addr % mbw, addr // mbw, mbw, mbh)
            st["forced_skip"] += sum(1 for dd in decs.values() if dd.forced_skip)
            if coded[-1] == PSKIP:
                local_cov["slice/trailing-skip-run"] = local_cov.get("slice/trailing-skip-run", 0) + 1
            if all(k == PSKIP for k in coded):
                local_cov["slice/all-skip"] = local_cov.get("slice/all-skip", 0) + 1
            if mbw == 1:
                local_cov["slice/mbw1"] = local_cov.get("slice/mbw1", 0) + 1
            if mbh == 1:
                local_cov["slice/mbh1"] = local_cov.get("slice/mbh1", 0) + 1
        st[stype][0] += 1
        st[stype][1] += 8 * len(nal)
        data += nal
        # independent decoder model, own reference chain
        fr = recon.recon_picture(fp, mbs, ref_r, mbinfo)
        if fr.yuv() != rec.yuv():
            msgs.append(f"frame {i}: recon.py != model recon")
        ref, ref_r = rec, fr
        want.append(crop_yuv(rec, W, H))
        types.append(("1" if idr else "0", stype))
        frame_num = (frame_num + 1) & 15
    t_model = time.process_time() - t0
    d = Path(keep) if keep else Path(tempfile.mkdtemp(prefix="pc_", dir="/tmp/claude-1000"))
    d.mkdir(parents=True, exist_ok=True)
    path = d / f"{case['name']}.264"
    path.write_bytes(bytes(data))
    pr = subprocess.run(["nice", "-n", "19", "ffmpeg", "-nostdin", "-v", "error", "-xerror", "-err_detect",
                         "explode", "-i", str(path), "-f", "rawvideo", "-"], capture_output=True)
    pp = subprocess.run(["nice", "-n", "19", "ffprobe", "-v", "error", "-show_frames", "-show_entries",
                         "frame=key_frame,pict_type", "-of", "csv=p=0", str(path)], capture_output=True, text=True)
    got_types = [tuple(l.split(",")) for l in pp.stdout.split()]
    if pr.returncode or pr.stderr.strip() or pp.stderr.strip():
        msgs.append(f"ffmpeg rc={pr.returncode} {pr.stderr.decode(errors='replace').strip()[:300]!r} "
                    f"ffprobe {pp.stderr.strip()[:200]!r}")
    if got_types != types:
        msgs.append(f"ffprobe types {''.join(t for _, t in got_types)} want {''.join(t for _, t in types)}")
    fsize = W * H * 3 // 2
    out = pr.stdout
    if len(out) != fsize * n:
        msgs.append(f"decoded {len(out) / fsize:.2f} frames, want {n}")
    bad = 0
    for i in range(min(n, len(out) // fsize)):
        g = out[i * fsize:(i + 1) * fsize]
        if g != want[i]:
            bad += 1
            if bad <= 3:
                k = next(j for j in range(fsize) if g[j] != want[i][j])
                msgs.append(f"frame {i}: {sum(1 for x, y in zip(g, want[i]) if x != y)} samples differ, "
                            f"first byte {k} (want {want[i][k]} got {g[k]})")
    if bad > 3:
        msgs.append(f"... {bad} frames differ in all")
    if not keep:
        path.unlink()
        d.rmdir()
    ok = not msgs
    if ok:
        for k, v in local_cov.items():
            cov[k] = cov.get(k, 0) + v
    return dict(ok=ok, msgs=msgs, st=st, bytes=len(data), t_model=t_model,
                t_all=time.process_time() - t0, frames=n)


# ---------------------------------------------------------------- cases

SIZES = [(32, 32), (48, 32), (40, 24), (64, 48), (72, 40), (100, 60), (16, 48), (80, 16), (176, 144), (168, 136)]
QPS = [0, 12, 26, 40, 51]


def me_cases(seed, quick):
    r = random.Random(seed)
    out = []
    defs = [
        ("static", {}),
        ("noisy_static", {"noise": 3}),
        ("pan_even_2_m2", {"v": (2, -2)}, "pan"),
        ("pan_even_m4_2", {"v": (-4, 2)}, "pan"),
        ("pan_odd_3_1", {"v": (3, 1)}, "pan"),
        ("pan_odd_m1_m3", {"v": (-1, -3)}, "pan"),
        ("pan_edge_10_6", {"v": (10, 6)}, "pan"),
        ("pan_xrange_36_0", {"v": (36, 0)}, "pan"),
        ("pan_yrange_0_18", {"v": (0, 18)}, "pan"),
        ("object", {}),
        ("object_odd", {"v": (3, -1), "objects": 3}, "object"),
        ("noise", {}),
        ("cuts", {}),
    ]
    k = 0
    for item in defs:
        name, kw = item[0], item[1]
        kind = item[2] if len(item) > 2 else name
        # each content kind at 2-3 (size, QP) combinations, rotating through sizes and QPs
        for j in range(1 if quick else 3):
            W, H = SIZES[k % len(SIZES)]
            if (W, H) in ((176, 144), (168, 136)) and kind == "noise":
                W, H = 64, 48
            qp = QPS[(k * 3 + j) % len(QPS)]
            k += 1
            n = 12 if quick else (20 if W * H <= 64 * 48 * 2 else 12)
            out.append(dict(name=f"me_{name}_{W}x{H}_qp{qp}", W=W, H=H, n=n, qp=qp, kind=kind, kw=kw,
                            mode="me", seed=r.randrange(1 << 30)))
    # phase-2 mode (odd MVs, 16-point refinement): not the exit criterion, a smoke check
    for W, H, qp, kind, kw in ((48, 32, 20, "pan", {"v": (3, 1)}), (64, 48, 30, "object", {"v": (1, 3)})):
        out.append(dict(name=f"me_oddmv_{kind}_{W}x{H}_qp{qp}", W=W, H=H, n=12, qp=qp, kind=kind, kw=kw,
                        mode="me", p=me.MeParams(even_only=False, refine_pts=16), seed=r.randrange(1 << 30)))
    return out


def rule_cases(seed, quick):
    r = random.Random(seed + 1)
    out = []
    geoms = [(16, 16), (16, 48), (64, 16), (32, 32), (48, 48), (80, 64), (176, 144)]
    mixes = [(0.2, 0.3), (0.4, 0.3), (0.05, 0.6), (0.1, 0.1)]
    for i, (W, H) in enumerate(geoms):
        for j, mix in enumerate(mixes[:2] if quick else mixes):
            qp = r.choice((6, 20, 30, 45))
            n = 6 if W * H > 64 * 48 else 11
            out.append(dict(name=f"rules_{W}x{H}_mix{j}_qp{qp}", W=W, H=H, n=n, qp=qp,
                            kind=r.choice(("pan", "object", "noisy_static")), kw={"v": (2, 2), "noise": 2},
                            mode="forced", mix=mix, seed=r.randrange(1 << 30)))
    return out


def long_cases(seed, quick):
    segs = [("pan", (2, 0)), ("object", (0, 0)), ("pan", (-2, 2)), ("cut", (0, 0)), ("pan", (3, -1)),
            ("pan", (0, -4)), ("object", (0, 0)), ("pan", (12, 0)), ("cut", (1, 1)), ("pan", (-1, -1)),
            ("pan", (0, 0)), ("pan", (-6, 2))]
    n = 60 if quick else 300
    return [dict(name=f"long_mixed_64x48_qp{qp}_{n}f", W=64, H=48, n=n, qp=qp, kind="mixed",
                 kw={"segments": segs, "seglen": 25}, mode="me", seed=seed * 1000 + qp) for qp in (22, 36)]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--group", default="me", choices=("me", "rules", "long", "all"))
    ap.add_argument("--only", help="run cases whose name contains this")
    ap.add_argument("--quick", action="store_true", help="fewer/shorter cases")
    ap.add_argument("--keep", help="keep the .264 files in this directory")
    ap.add_argument("--model-dir", help="import me.py/mvpred.py from here (mutation runs)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--cov-file", help="JSON file the rule coverage is merged into (runs split into chunks)")
    a = ap.parse_args()
    cases = []
    if a.group in ("me", "all"):
        cases += me_cases(a.seed, a.quick)
    if a.group in ("rules", "all"):
        cases += rule_cases(a.seed, a.quick)
    if a.group in ("long", "all"):
        cases += long_cases(a.seed, a.quick)
    if a.only:
        cases = [c for c in cases if a.only in c["name"]]
    if a.list:
        for c in cases:
            print(c["name"], c["n"])
        return 0
    if a.model_dir:
        print(f"models from {me.__file__}, {mvpred.__file__}")
        assert Path(me.__file__).parent == Path(a.model_dir).resolve() == Path(mvpred.__file__).parent
    cov, n_bad = {}, 0
    tot = {"I": [0, 0], "P": [0, 0], PSKIP: 0, P16: 0, I4: 0, I16: 0, "forced_skip": 0}
    t0 = time.time()
    for c in cases:
        res = run_case(c, a.keep, cov)
        s = res["st"]
        for k in tot:
            if isinstance(tot[k], list):
                tot[k][0] += s[k][0]
                tot[k][1] += s[k][1]
            else:
                tot[k] += s[k]
        npmb = s[PSKIP] + s[P16] + s[I4] + s[I16]
        sh = (lambda x: f"{100 * x / npmb:4.0f}%") if npmb else (lambda x: "   -")
        ib = s["I"][1] / max(1, s["I"][0])
        pb = s["P"][1] / max(1, s["P"][0])
        print(f"{'ok  ' if res['ok'] else 'FAIL'} {c['name']:34s} {c['n']:3d}f skip {sh(s[PSKIP])} "
              f"P16 {sh(s[P16])} intra {sh(s[I4] + s[I16])} | bits/frame I {ib:7.0f} P {pb:7.0f} "
              f"| {res['t_all']:5.1f}s", flush=True)
        for m in res["msgs"]:
            print("      " + m)
        n_bad += not res["ok"]
    npmb = tot[PSKIP] + tot[P16] + tot[I4] + tot[I16]
    if npmb:
        print(f"P-picture MBs {npmb}: skip {100 * tot[PSKIP] / npmb:.1f}%, P16 {100 * tot[P16] / npmb:.1f}%, "
              f"intra {100 * (tot[I4] + tot[I16]) / npmb:.1f}% (forced skip decisions {tot['forced_skip']}); "
              f"frames I {tot['I'][0]} P {tot['P'][0]}")
    if a.cov_file:
        import json
        cf = Path(a.cov_file)
        old = json.loads(cf.read_text()) if cf.exists() else {}
        for k, v in old.items():
            cov[k] = cov.get(k, 0) + v
        cf.write_text(json.dumps(cov, indent=0, sort_keys=True))
    print("rule coverage (coded MBs of passing streams" + (", merged with " + a.cov_file if a.cov_file else "")
          + "):")
    for k in sorted(cov):
        print(f"  {k:34s} {cov[k]}")
    miss = [k for k in REQUIRED if k not in cov]
    print("required rules missing: " + (", ".join(miss) if miss else "none"))
    print(f"{len(cases)} cases, {n_bad} failed, {time.time() - t0:.0f} s wall")
    return 1 if n_bad else 0


if __name__ == "__main__":
    sys.exit(main())
