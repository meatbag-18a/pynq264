"""Reference models for the HDMI RTL testbenches, written from the DVI 1.0
and HDMI 1.4 specifications (not from the RTL):

- TmdsEncoder: 8b/10b video encoder with running disparity (DVI §3.2.2)
- tmds_decode / is_valid_video: decoder and code-space check
- TERC4, control tokens, guard bands
- bch_ecc: BCH(32,24)/(64,56) parity, G(x) = 1 + x^6 + x^7 + x^8, by
  polynomial division (independent of the RTL's shift-register form)
- Sink: walks three symbol streams like an HDMI sink, splits periods,
  decodes video, data-island packets (with ECC check), sync.
"""

CTRL = {0b00: 0b1101010100, 0b01: 0b0010101011, 0b10: 0b0101010100, 0b11: 0b1010101011}
CTRL_INV = {v: k for k, v in CTRL.items()}
TERC4 = [0b1010011100, 0b1001100011, 0b1011100100, 0b1011100010,
         0b0101110001, 0b0100011110, 0b0110001110, 0b0100111100,
         0b1011001100, 0b0100111001, 0b0110011100, 0b1011000110,
         0b1010001110, 0b1001110001, 0b0101100011, 0b1011000011]
TERC4_INV = {v: k for k, v in enumerate(TERC4)}
GUARD_VID = [0b1011001100, 0b0100110011, 0b1011001100]
GUARD_DATA = 0b0100110011


def popcount(v):
    return bin(v).count("1")


class TmdsEncoder:
    def __init__(self):
        self.cnt = 0

    def video(self, d):
        n1d = popcount(d)
        bits = [(d >> i) & 1 for i in range(8)]
        qm = [bits[0]]
        use_xnor = n1d > 4 or (n1d == 4 and bits[0] == 0)
        for i in range(1, 8):
            v = qm[i - 1] ^ bits[i]
            qm.append(1 - v if use_xnor else v)
        qm8 = 0 if use_xnor else 1
        n1 = sum(qm)
        n0 = 8 - n1
        qmv = sum(b << i for i, b in enumerate(qm))
        inv = (~qmv) & 0xFF
        if self.cnt == 0 or n1 == n0:
            q9 = 1 - qm8
            low = qmv if qm8 else inv
            self.cnt += (n1 - n0) if qm8 else (n0 - n1)
        elif (self.cnt > 0 and n1 > n0) or (self.cnt < 0 and n0 > n1):
            q9 = 1
            low = inv
            self.cnt += 2 * qm8 + (n0 - n1)
        else:
            q9 = 0
            low = qmv
            self.cnt += -2 * (1 - qm8) + (n1 - n0)
        return (q9 << 9) | (qm8 << 8) | low

    def other(self, sym):
        self.cnt = 0
        return sym


def tmds_decode(s):
    qm = (~s & 0xFF) if (s >> 9) & 1 else (s & 0xFF)
    d = qm & 1
    for i in range(1, 8):
        b = ((qm >> i) ^ (qm >> (i - 1))) & 1
        if not (s >> 8) & 1:
            b ^= 1
        d |= b << i
    return d


def _valid_video_set():
    """Every code TmdsEncoder can emit, over all bytes and disparity states."""
    out = set()
    for d in range(256):
        for cnt in range(-10, 12, 2):
            e = TmdsEncoder()
            e.cnt = cnt
            out.add(e.video(d))
    return out


VALID_VIDEO = _valid_video_set()


def is_invalid(s):
    return not (s in CTRL_INV or s in TERC4_INV or s in VALID_VIDEO or s in GUARD_VID or s == GUARD_DATA)


def bch_ecc(bits):
    """Parity (8 bits, as an int with parity bit 0 sent first) for a list of
    data bits in transmission order. Systematic BCH with g(x) = 1+x^6+x^7+x^8:
    the bit sent first is the highest-order message coefficient
    after reversal; HDMI sends the LSB of each byte first and treats the
    first bit as the coefficient of x^0 of the reflected register, which is
    the same as polynomial division of the bit-reversed message."""
    # Reflected (LSB-first) division: process bits in order, register r
    # holds remainder coefficients, r bit i = coefficient of x^(7-i)
    # under reflection. Equivalent long-division on reversed polynomial:
    n = len(bits)
    # message polynomial m(x) with bits[0] as coefficient of x^(n-1) after
    # reflection -> build reversed list and do textbook division.
    poly = [0] * (n + 8)
    for i, b in enumerate(bits):
        poly[i] = b                       # poly[i] = coeff of x^(n+7-i)
    g = [1, 1, 1, 0, 0, 0, 0, 0, 1]       # g reversed: x^8 + x^7 + x^6 + 1 reflected = 1 + x + x^2 + x^8
    for i in range(n):
        if poly[i]:
            for j in range(9):
                poly[i + j] ^= g[j]
    rem = poly[n:]
    return sum(b << i for i, b in enumerate(rem))


def bch_ecc_lfsr(bits):
    """The same parity computed with the reflected shift register, for a
    self-check of bch_ecc."""
    e = 0
    for b in bits:
        fb = (e ^ b) & 1
        e >>= 1
        if fb:
            e ^= 0b10000011
    return e


def bytes_to_bits(bs):
    return [(b >> i) & 1 for b in bs for i in range(8)]


class Packet:
    def __init__(self, hb, sbs, hdr_ok, sb_ok):
        self.hb = hb            # [HB0, HB1, HB2]
        self.sb = sbs           # 4 x [SB0..SB6]
        self.hdr_ok = hdr_ok
        self.sb_ok = sb_ok

    @property
    def type(self):
        return self.hb[0]

    def payload(self):
        """InfoFrame PB0..PB27."""
        return [b for sb in self.sb for b in sb]


def packet_from_nibbles(nib):
    """nib: 32 tuples (ch0, ch1, ch2) of TERC4 values for one packet."""
    hbits = [(n[0] >> 2) & 1 for n in nib]
    sbits = [[0] * 64 for _ in range(4)]
    for k, n in enumerate(nib):
        for i in range(4):
            sbits[i][2 * k] = (n[1] >> i) & 1
            sbits[i][2 * k + 1] = (n[2] >> i) & 1
    hb = [sum(hbits[8 * j + i] << i for i in range(8)) for j in range(3)]
    hpar = sum(hbits[24 + i] << i for i in range(8))
    hdr_ok = hpar == bch_ecc(hbits[:24])
    sbs, sb_ok = [], []
    for i in range(4):
        sb = [sum(sbits[i][8 * j + t] << t for t in range(8)) for j in range(7)]
        par = sum(sbits[i][56 + t] << t for t in range(8))
        sbs.append(sb)
        sb_ok.append(par == bch_ecc(sbits[i][:56]))
    # bit 3 of channel 0: 0 on the first character of each packet
    first_ok = ((nib[0][0] >> 3) & 1) == 0 and all(((n[0] >> 3) & 1) == 1 for n in nib[1:])
    p = Packet(hb, sbs, hdr_ok and first_ok, sb_ok)
    return p


def packet_nibbles(hb, sbs, hv=0):
    """Encoder counterpart of packet_from_nibbles: 32 (ch0, ch1, ch2) TERC4
    values for header bytes hb = [HB0, HB1, HB2] and four subpackets of 7
    bytes, parity from bch_ecc. hv: {vsync, hsync} on channel 0 bits 1:0."""
    hbits = bytes_to_bits(hb)
    hbits += [(bch_ecc(hbits) >> i) & 1 for i in range(8)]
    sbits = []
    for sb in sbs:
        b = bytes_to_bits(sb)
        sbits.append(b + [(bch_ecc(b) >> i) & 1 for i in range(8)])
    nib = []
    for k in range(32):
        c0 = ((0 if k == 0 else 1) << 3) | (hbits[k] << 2) | (hv & 3)
        c1 = sum(sbits[i][2 * k] << i for i in range(4))
        c2 = sum(sbits[i][2 * k + 1] << i for i in range(4))
        nib.append((c0, c1, c2))
    return nib


class Sink:
    """Feeds on (s0, s1, s2) symbol tuples, one per pixel clock."""

    def __init__(self):
        self.state = "ctrl"
        self.pre = None
        self.pre_len = 0
        self.last_ctl = None
        self.guard_left = 0
        self.island = []
        self.packets = []       # (line_index, Packet)
        self.errors = []
        self.hs = self.vs = 0
        self.lines = []         # list of lists of (r,g,b) for active lines
        self.cur_line = None
        self.frames = []        # completed frames: list of lines
        self.prev_vs = 0
        self.line_no = 0
        self.disparity = [TmdsEncoder() for _ in range(3)]
        self.symbols = 0
        self.last_sync = []     # (hs, vs) per symbol

    def err(self, msg):
        if len(self.errors) < 50:
            self.errors.append(f"sym {self.symbols}: {msg}")

    def push(self, s):
        self.symbols += 1
        allctrl = all(x in CTRL_INV for x in s)
        if allctrl:
            if self.state == "video":
                self.end_line()
            if self.state == "island_data":
                self.err("island ended without trailing guard band")
            if self.state not in ("ctrl",):
                pass
            self.state = "ctrl"
            c0 = CTRL_INV[s[0]]
            self.hs, self.vs = c0 & 1, (c0 >> 1) & 1
            ctl = (CTRL_INV[s[1]], CTRL_INV[s[2]])
            if ctl == self.last_ctl:
                self.pre_len += 1
            else:
                self.pre_len = 1
                self.last_ctl = ctl
            if ctl == (0b01, 0b00) and self.pre_len >= 8:
                self.pre = "video"
            elif ctl == (0b01, 0b01) and self.pre_len >= 8:
                self.pre = "island"
            elif ctl == (0b00, 0b00):
                self.pre = None
            self.track_vsync()
            for e in self.disparity:
                e.cnt = 0
            return
        if self.state == "ctrl":
            if self.pre == "video":
                self.state = "vguard"
                self.guard_left = 2
            elif self.pre == "island":
                self.state = "island_lead"
                self.guard_left = 2
            else:
                self.state = "video"     # DVI
                self.cur_line = []
            self.pre = None
        if self.state == "vguard":
            if list(s) != GUARD_VID:
                self.err(f"bad video guard band {s}")
            self.guard_left -= 1
            if self.guard_left == 0:
                self.state = "video"
                self.cur_line = []
            return
        if self.state == "island_lead":
            self.check_dguard(s)
            self.guard_left -= 1
            if self.guard_left == 0:
                self.state = "island_data"
                self.island = []
            return
        if self.state == "island_data":
            if s[1] == GUARD_DATA and s[2] == GUARD_DATA:
                self.check_dguard(s)
                if len(self.island) % 32:
                    self.err(f"island of {len(self.island)} characters")
                for i in range(0, len(self.island) - 31, 32):
                    self.packets.append((self.line_no, packet_from_nibbles(self.island[i:i + 32])))
                self.state = "island_trail"
                self.guard_left = 1
                return
            try:
                nib = tuple(TERC4_INV[x] for x in s)
            except KeyError:
                self.err(f"non-TERC4 symbol in island {s}")
                nib = (0, 0, 0)
            self.hs, self.vs = nib[0] & 1, (nib[0] >> 1) & 1
            self.track_vsync()
            self.island.append(nib)
            return
        if self.state == "island_trail":
            self.check_dguard(s)
            self.guard_left -= 1
            if self.guard_left == 0:
                self.state = "after_island"
            return
        if self.state == "after_island":
            self.err("data after island trailing guard band without control period")
            return
        if self.state == "video":
            px = []
            for i in range(3):
                exp_enc = self.disparity[i]
                d = tmds_decode(s[i])
                if s[i] not in VALID_VIDEO:
                    self.err(f"invalid video symbol ch{i} {s[i]:010b}")
                elif exp_enc.video(d) != s[i]:
                    self.err(f"disparity mismatch ch{i}")
                px.append(d)
            # channel 0 = blue, 1 = green, 2 = red
            self.cur_line.append((px[2], px[1], px[0]))

    def check_dguard(self, s):
        if s[1] != GUARD_DATA or s[2] != GUARD_DATA:
            self.err(f"bad data guard band {s}")
        if s[0] not in TERC4_INV or (TERC4_INV[s[0]] >> 2) != 0b11:
            self.err(f"bad channel 0 data guard band {s[0]:010b}")
        else:
            n = TERC4_INV[s[0]]
            self.hs, self.vs = n & 1, (n >> 1) & 1

    def end_line(self):
        self.lines.append(self.cur_line)
        self.cur_line = None

    def track_vsync(self):
        if self.vs and not self.prev_vs:
            self.frames.append(self.lines)
            self.lines = []
        if self.hs and not getattr(self, "prev_hs", 0):
            self.line_no += 1
        self.prev_hs = self.hs
        self.prev_vs = self.vs


# --- self-checks of the model itself ---------------------------------------
def _selfcheck():
    import random
    rnd = random.Random(1)
    for _ in range(200):
        n = rnd.choice([24, 56])
        bits = [rnd.getrandbits(1) for _ in range(n)]
        assert bch_ecc(bits) == bch_ecc_lfsr(bits), "BCH models disagree"
    e = TmdsEncoder()
    for _ in range(5000):
        d = rnd.getrandbits(8)
        s = e.video(d)
        assert tmds_decode(s) == d
        assert -10 <= e.cnt <= 10
    for _ in range(50):
        hb = [rnd.getrandbits(8) for _ in range(3)]
        sbs = [[rnd.getrandbits(8) for _ in range(7)] for _ in range(4)]
        p = packet_from_nibbles(packet_nibbles(hb, sbs))
        assert p.hb == hb and p.sb == sbs and p.hdr_ok and all(p.sb_ok), "packet encoder"
    # control tokens / TERC4 / guard must not be mistaken for each other
    assert not set(CTRL.values()) & set(TERC4)
    assert not set(CTRL.values()) & VALID_VIDEO


_selfcheck()
