# Floorplans for plan.py / region_args.py: prefix -> (x0, y0, x1, y1), tile grid, inclusive.
# 'blocks' and 'sub': census only (whole device), for the per-block demand table.
PLANS['blocks'] = [(p, (0, 0, 186, 156)) for p in (
    'enc.core.u_s1.', 'enc.core.u_ip.', 'enc.core.u_win.', 'enc.core.u_win.cb', 'enc.core.u_psad.', 'enc.core.u_p.u_me.',
    'enc.core.u_p.u_mc.', 'enc.core.u_p.u_mvp.', 'enc.core.u_p.', 'enc.core.u_x.u_inv.', 'enc.core.u_x.u_fwd.',
    'enc.core.u_x.u_ldc.', 'enc.core.u_x.u_q.', 'enc.core.u_x.', 'enc.core.u_wr.', 'enc.core.u_cb.', 'enc.core.u_mbw.',
    'enc.core.u_cavlc.', 'enc.core.u_pk.', 'enc.core.u_feed.', 'enc.core.u_sh.', 'enc.core.psad_', 'enc.core.ly_',
    'enc.core.s1a_', 'enc.core.', 'enc.')]
PLANS['sub'] = [(p, (0, 0, 186, 156)) for p in (
    'enc.core.u_s1.u_sad.', 'enc.core.u_s1.u_pacc.', 'enc.core.u_s1.', 'enc.core.u_win.cb', 'enc.core.u_win.lb', 'enc.core.u_win.',
    'enc.core.u_ip.', 'enc.core.u_p.u_me.', 'enc.core.u_p.u_mc.', 'enc.core.u_p.u_mvp.', 'enc.core.u_p.u_co', 'enc.core.u_p.u_dec.', 'enc.core.u_p.',
    'enc.core.u_x.u_ro.', 'enc.core.u_x.u_co.', 'enc.core.u_x.u_cdc', 'enc.core.u_x.u_arb.', 'enc.core.u_x.',
    'enc.core.s1f', 'enc.core.cx', 'enc.core.c_data', 'enc.core.m_', 'enc.core.cb_rdata', 'enc.core.st_', 'enc.core.',
    'enc.nalwr.', 'enc.regs.', 'enc.feeder.', 'enc.seq.', 'enc.idx.', 'enc.refrd.', 'enc.recwr.', 'enc.', 'ps.cap.', 'ps.')]
C = 'enc.core.'
S3 = [C + 'u_mbw.', C + 'u_cavlc.', C + 'u_pk.', C + 'u_sh.', C + 'u_feed.', C + 'u_arb.']
def grp(prefixes, r): return [(p, r) for p in prefixes]
# Plan A (coarse): pipeline stages. P (window cache, both SAD consumers, ME/MC/MV prediction) is bound by its 42.5
# BRAM36 to columns 59 and 93 over y 0-129; S1 (intra) takes the pocket under the PS and its DSP columns 28/39;
# S2 (intra prediction, transform, recon writer, coefficient buffer) the rest of the middle band (it encloses P and
# shares its slack); S3 (entropy) the bottom right under the capture region (overlapping S2 by two columns, x 119-122).
PLANS['A'] = (grp([C + 'u_win.', C + 'u_psad.', C + 'u_p.', C + 'ly_', C + 'psad_'], (58, 0, 97, 129))
              + grp([C + 'u_s1.'], (0, 105, 57, 156))
              + grp([C + 'u_ip.', C + 'u_x.', C + 'u_wr.', C + 'u_cb.'], (58, 0, 122, 156))
              + grp(S3, (119, 104, 186, 156)))
# Plan B (finer): one region per large block; the P cluster (window, ly_data, psad_a/b, the SAD array, ME, MC: 512-bit
# buses between them) stays one region; u_x split into its forward half (fwd, q, ldc: q's DSPs in column 68) and the
# rest (s2_xform top, inv, ro, co, cdc), overlapping where the s2_xform hub talks to both; u_wr and u_cb left free.
PLANS['B'] = (grp([C + 'u_s1.'], (0, 105, 57, 156))
              + grp([C + 'u_win.', C + 'u_psad.', C + 'u_p.u_me.', C + 'u_p.u_mc.', C + 'ly_', C + 'psad_'], (58, 0, 97, 124))
              + grp([C + 'u_p.'], (58, 95, 97, 140))
              + grp([C + 'u_x.u_q.', C + 'u_x.u_fwd.', C + 'u_x.u_ldc.'], (68, 0, 118, 60))
              + grp([C + 'u_x.'], (81, 30, 118, 104))
              + grp([C + 'u_ip.'], (58, 105, 118, 156))
              + grp([C + 'u_mbw.', C + 'u_pk.', C + 'u_arb.'], (119, 104, 150, 156))
              + grp([C + 'u_cavlc.', C + 'u_feed.', C + 'u_sh.'], (143, 104, 186, 156)))
# Plan C (cp27): plan B plus two regions for unconstrained logic that cp26 PB pulled apart (07-results "cp26"):
# ps.cap (FCLK0 audio capture DMA; PB spread it over x 57-129 and aclk fell to 80.8 MHz, worst path in
# cap_audio's avail/sent_w logic) back into the capture rectangle, where cp25 had it (aclk 112 MHz); enc.seq
# (clk_core's worst PB path, enc.seq.st -> u_win, an 89-tile hop) into the P cluster's rectangle, beside u_win.
PLANS['C'] = PLANS['B'] + [('ps.cap.', (119, 0, 183, 103)), ('enc.seq.', (58, 0, 97, 124))]
# Plan D (cp27): plan C without the overlap of the P cluster (x 58-97) and the rest of u_x (B/C: x 81-118,
# y 30-104). cp26 EB (plan B) plateaued at ~700 overused wires in that overlap (x 72-96, y 64-96: u_mc,
# u_x.u_inv, short wires and LUT-input pins). u_x's rest moves right of the P cluster's BRAM column 93.
PLANS['D'] = [r if r[0] != C + 'u_x.' else (C + 'u_x.', (98, 30, 118, 104)) for r in PLANS['C']]   # too small: 93 %, no BRAM
def _ux(rect): return [r if r[0] != C + 'u_x.' else (C + 'u_x.', rect) for r in PLANS['C']]
PLANS['D88'] = _ux((88, 30, 118, 104))
PLANS['D90'] = _ux((90, 20, 118, 104))
PLANS['D93'] = _ux((93, 10, 118, 104))
# Plan D93e (cp32): D93 plus one region for the encoder's four AXI masters (HP2: refrd, nalwr; HP3: feeder,
# recwr), unconstrained in D93 and pulled apart: cp31 E7's routed limit was enc.nalwr's issue chain with hops of
# 56-80 tiles (one through the capture rectangle). The CLB columns 53, 54, 57 between the PS and BRAM column 59
# (nalwr's data FIFO) for y 0-100, where P7 put most of their cells next to the PS7's HP pins; overlaps the
# P cluster only on BRAM column 59.
PLANS['D93e'] = PLANS['D93'] + grp(['enc.nalwr.', 'enc.feeder.', 'enc.recwr.', 'enc.refrd.'], (53, 0, 59, 100))
# Plan D93f (2026-12-16, user): D93e with the capture rectangle 8 rows lower (x 119-183, y 0-95; b., fe. and ps.cap.;
# 56-58 % LUT-full at y 0-103 in cp31) and S3's u_cavlc / u_feed / u_sh moved off u_mbw's columns (x 143-150 were
# shared since plan B; rule: u_cavlc must not overlap u_mbw) into x 151-186, y 96-156, room for the planned
# 4-levels-per-clock CAVLC. Watch the capture side's routing (clk_px, clk_sys) on its first route.
_CAPF = (119, 0, 183, 95)
_S3F = (151, 96, 186, 156)
PLANS['D93f'] = ([('b.', _CAPF), ('fe.', _CAPF)]
                 + [(p, _CAPF) if p == 'ps.cap.' else (p, _S3F) if p in (C + 'u_cavlc.', C + 'u_feed.', C + 'u_sh.') else (p, r)
                    for p, r in PLANS['D93e']])
# Plan D93g (2026-12-16): D93f + agent C's OREG stage (hdmi_tx_phy: 31 keep-named oreg_* flip-flops, tx1, in front
# of the OSERDESE2 inputs) in the CLB column next to the HDMI OUT IOIs (x 176, y 16-35). The prefix must be exactly
# `b.txp.oreg_` (a plain `b.txp.` catches the repeater flops and tx_rst through net aliases). 31 FFs nested in the
# capture rectangle: check "31 of 31 labelled cells constrained" in the log (docs/phases/data/tx-C.md).
PLANS['D93g'] = PLANS['D93f'] + [('b.txp.oreg_', (176, 16, 176, 35))]
# Plan D93h (2026-12-16, user): D93g with the capture rectangle 4 rows taller again (x 119-183, y 0-99; b., fe.,
# ps.cap.): cp33 (D93g, y 0-95, with the full hdmi_diag) left 72-246 capture flip-flops outside in HeAP and two of
# three placements died on a carry chain. u_cavlc/u_feed/u_sh start above it (x 151-186, y 100-156): no overlap with
# the capture rectangle nor u_mbw (x 119-150).
_CAPH = (119, 0, 183, 99)
_S3H = (151, 100, 186, 156)
PLANS['D93h'] = [(p, _CAPH) if p in ('b.', 'fe.', 'ps.cap.') else (p, _S3H) if r == _S3F else (p, r)
                 for p, r in PLANS['D93g']]
# Plan D93i (2026-12-16): D93h with S3 re-split for CAVLC option A (K = 4 + 4-code walker + trims + header merge:
# u_cavlc +1,080 LUT, u_mbw +213, block alone). u_mbw/u_pk/u_arb x 119-140, u_cavlc/u_feed/u_sh x 141-186, both
# y 100-156 (u_mbw also takes the free rows y 100-103). plan.py on cp31 P7 + the estimated growth: u_mbw group
# ~2,410 / 3,360 LUT positions (~72 %), u_cavlc group ~3,640 / 5,184 (~70 %) (D93h: ~52 % / ~94 %). No overlap
# between them or with the capture rectangle (y 0-99). DSP column x 147 now lies in u_cavlc's rectangle; the u_mbw
# group has no DSP in the current netlist (plan.py's "1 DSP" there was cp31's stray u_win div3 DSP, gone since cp32).
def _s3split(b):   # u_mbw/u_pk/u_arb x 119..b-1, u_cavlc/u_feed/u_sh x b..186, both y 100-156
    m3 = (C + 'u_mbw.', C + 'u_pk.', C + 'u_arb.'); c3 = (C + 'u_cavlc.', C + 'u_feed.', C + 'u_sh.')
    return [(p, (119, 100, b - 1, 156)) if p in m3 else (p, (b, 100, 186, 156)) if p in c3 else (p, r)
            for p, r in PLANS['D93h']]
PLANS['D93i'] = _s3split(141)
# Plan D93j (2026-12-16): D93i + the BUFR-clocked TX logic of tx-D (agent, docs/phases/data/tx-D.md) in clock region
# X1Y2 (CLB rows y 1-51) next to the HDMI OUT IOIs: tx_cdc (171 cells) and the TX clock controller's BUFR-side
# flops (b.txc.tck.mm.bck., 15 of 17; the 2 others are the BUFIO/BUFR cells) at x 162-176, y 10-45; C's
# b.txp.oreg_ stays at x 176, y 16-35 (inside it). Expect "171 of 171" / "15 of 17" in the region log.
PLANS['D93j'] = PLANS['D93i'] + [('b.txc.cdc.', (162, 10, 176, 45)), ('b.txc.tck.mm.bck.', (162, 10, 176, 45))]
