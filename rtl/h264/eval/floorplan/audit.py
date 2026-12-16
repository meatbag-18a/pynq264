#!/usr/bin/env python3
"""Pre-flight floorplan audit: what a plan leaves unconstrained or puts in the wrong region, before a host package.

    audit.py <labels.tsv> <synth top.json> [--plan NAME] [--all]
    (--plan: the plan's rectangles, so C ignores loads in another region of the same rectangle)
    (labels.tsv: from rtl/h264/eval/floorplan/check.sh <plan> <netlist> -> build/floorplan/chk_<plan>_<netlist>/)

Every routed clk_core limit so far was logic placed far from its partners, not deep logic: cp29 enc.feeder
(no region), cp31 E7 enc.nalwr (no region) and two u_win DSPs the matcher missed, cp31 E8 a core reset
synchroniser inside the capture rectangle. This flags those cases from the fork's own region labels:

  A. hard cells (DSP48E1, RAMB*, also LUT-RAM) with no label inside a block that has regions elsewhere;
  B. blocks (hierarchy prefixes) whose cells are mostly unlabelled: unconstrained, so pulled apart;
  C. registers / DSPs / BRAMs whose label differs from the label most of their loads have (a cell held in one
     region driving logic in another: the reset-synchroniser case), with >= 8 labelled loads.

A cell's block comes from its name (hierarchical names; `$flatten\\a.\\b.\\` is read as `a.b.`) or, for anonymous
cells ($abc$..., $auto$...), from the name of the first named net it drives in the synthesised netlist.
The labels.tsv names are the packed netlist's; registers, DSPs, BRAMs and LUTs keep their synthesised names.
Exit status 1 if A or C finds anything, so a package script can stop on it.
"""
import collections
import json
import re
import sys

HARD = ('DSP48', 'RAMB', 'FIFO')
SEQ = ('FD', 'DSP48', 'RAMB', 'FIFO', 'SRL')


def norm(name):
    """Hierarchical part of a cell or net name ('' for anonymous)."""
    if name.startswith('$flatten\\'):
        name = name[len('$flatten\\'):].replace('\\', '')
        return name.split('$', 1)[0]
    if name.startswith('$'):
        return ''
    return name.split('/', 1)[0].split('$', 1)[0]


def block_of(h, depth):
    """Block of a hierarchical name: its instance path (drop the signal / cell name and bit indices)."""
    parts = [p for p in re.sub(r'\[\d+\]', '', h).split('.') if p != '']
    while parts and parts[-1].isdigit():
        parts.pop()
    if h.endswith('.'):
        inst = parts
    else:
        inst = parts[:-1]
    return '.'.join(inst[:depth]) + '.' if inst else '(top)'


def main():
    lab_file, json_file = sys.argv[1], sys.argv[2]
    show_all = '--all' in sys.argv
    rect = {}
    if '--plan' in sys.argv:
        import os
        pn = sys.argv[sys.argv.index('--plan') + 1]
        g = {'__file__': os.path.join(os.path.dirname(os.path.abspath(__file__)), 'plan.py'), '__name__': 'plan_lib'}
        import runpy
        sys_argv, sys.argv = sys.argv, ['plan.py', '--none']
        try:
            mod_ns = runpy.run_path(g['__file__'], run_name='plan_lib')
        finally:
            sys.argv = sys_argv
        rect = dict(mod_ns['with_cap'](mod_ns['PLANS'][pn]))
    labels = {}
    for line in open(lab_file):
        f = line.rstrip('\n').split('\t')
        if len(f) >= 2:
            labels[f[0]] = f[1]
    j = json.load(open(json_file))
    mod = next(v for v in j['modules'].values() if v.get('attributes', {}).get('top'))
    cells = mod['cells']
    bitname = {}
    for n, v in mod['netnames'].items():
        if n.startswith('$'):
            continue
        for i, b in enumerate(v['bits']):
            if isinstance(b, int) and b not in bitname:
                bitname[b] = n
    sinks = collections.defaultdict(list)
    outs = {}
    for cn, c in cells.items():
        dirs = c.get('port_directions', {})
        o = []
        for p, bits in c['connections'].items():
            for b in bits:
                if not isinstance(b, int):
                    continue
                if dirs.get(p) == 'output':
                    o.append(b)
                else:
                    sinks[b].append(cn)
        outs[cn] = o

    def cell_block(cn, depth=3):
        h = norm(cn)
        if h:
            return block_of(h, depth)
        for b in outs.get(cn, ()):
            if b in bitname:
                return block_of(bitname[b], depth)
        return None

    regions = sorted({l for l in labels.values() if l != '-'})
    # regioned blocks: a label is a prefix; a block "has regions" if some region prefix starts with its top two levels
    def has_region_near(blk):
        top = '.'.join(blk.split('.')[:2])
        return any(r.startswith(top) for r in regions)

    # ---- A: unlabelled hard cells (and LUT-RAM) of blocks that have regions
    a_rows = []
    for cn, l in labels.items():
        if l != '-':
            continue
        t = cells.get(cn, {}).get('type', '')
        lutram = '/DPR' in cn or '/SPR' in cn or t.startswith('RAM') and not t.startswith('RAMB')
        if not (t.startswith(HARD) or lutram):
            continue
        blk = cell_block(cn, 4) or '?'
        if has_region_near(blk):
            a_rows.append((blk, t or 'LUT-RAM', cn))
    # ---- B: blocks by label mix
    per_blk = collections.defaultdict(collections.Counter)
    anon = 0
    for cn, l in labels.items():
        blk = cell_block(cn, 3)
        if blk is None:
            anon += 1
            continue
        per_blk[blk][l] += 1
    b_rows = []
    for blk, cnt in per_blk.items():
        tot = sum(cnt.values())
        un = cnt.get('-', 0)
        if tot >= 20 and un / tot >= 0.5:
            b_rows.append((un, tot, blk, cnt.most_common(3)))
    b_rows.sort(reverse=True)
    # ---- C: sequential cells whose label differs from their loads' majority
    c_rows = []
    for cn, c in cells.items():
        t = c.get('type', '')
        if not t.startswith(SEQ) or cn not in labels:
            continue
        mine = labels[cn]
        ll = collections.Counter()
        for b in outs.get(cn, ()):
            for s in sinks.get(b, ()):
                ls = labels.get(s)
                if ls and ls != '-':
                    ll[ls] += 1
        n = sum(ll.values())
        if n < 8:
            continue
        top, k = ll.most_common(1)[0]
        same_rect = mine in rect and top in rect and rect[mine] == rect[top]
        if top != mine and k / n >= 0.75 and not (mine != '-' and top.startswith(mine)) and not same_rect:
            q = bitname.get(outs[cn][0], '?') if outs.get(cn) else '?'
            src = c.get('attributes', {}).get('src', '').split('|')[0].split('rtl/')[-1]
            c_rows.append((n, mine, top, k, cn, q, src))
    c_rows.sort(reverse=True)

    print(f'labels: {len(labels)} cells, {sum(1 for l in labels.values() if l == "-")} unlabelled, '
          f'{len(regions)} region prefixes; {anon} anonymous cells with no named output net (not attributed)')
    print(f'\nA. unlabelled DSP / BRAM / LUT-RAM in blocks that have regions: {len(a_rows)}')
    by = collections.Counter((b, t) for b, t, _ in a_rows)
    for (b, t), k in by.most_common(40 if not show_all else None):
        ex = next(cn for bb, tt, cn in a_rows if bb == b and tt == t)
        print(f'   {k:5d} {t:10s} {b:40s} e.g. {ex[:90]}')
    print(f'\nB. blocks with >= 20 cells, >= 50 % unlabelled (unconstrained: pulled apart): {len(b_rows)}')
    for un, tot, blk, mc in b_rows[:40 if not show_all else None]:
        print(f'   {un:6d} of {tot:6d} unlabelled  {blk:40s} labels {", ".join(f"{l}:{k}" for l, k in mc)}')
    print(f'\nC. registers / DSPs / BRAMs held in another region than most of their loads: {len(c_rows)}')
    for n, mine, top, k, cn, q, src in c_rows[:40 if not show_all else None]:
        print(f'   {mine or "-":22s} -> loads in {top:22s} {k}/{n}  {q:40s} {src[:60]}')
    sys.exit(1 if (a_rows or c_rows) else 0)


if __name__ == '__main__':
    main()
