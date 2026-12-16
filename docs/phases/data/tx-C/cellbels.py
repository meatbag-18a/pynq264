#!/usr/bin/env python3
"""Print type, NEXTPNR_BEL and name of cells whose name or src attribute
matches a regex, streaming a big nextpnr JSON (placed or routed)."""
import re
import sys

path, pat = sys.argv[1], re.compile(sys.argv[2])
in_cells = False
cur = None
info = {}
cell_re = re.compile(r'^        "(.*)": \{$')


def flush():
    if cur is not None and (pat.search(cur) or pat.search(info.get('src', ''))):
        print(info.get('type', '?'), info.get('bel', '-'), cur)


with open(path) as f:
    for line in f:
        if line.startswith('      "cells": {'):
            in_cells = True
            continue
        if in_cells and line.startswith('      "netnames"'):
            in_cells = False
            continue
        if not in_cells:
            continue
        m = cell_re.match(line.rstrip('\n'))
        if m:
            flush()
            cur, info = m.group(1), {}
            continue
        s = line.strip()
        if s.startswith('"type":'):
            info.setdefault('type', s.split(':', 1)[1].strip().strip(',').strip('"'))
        elif s.startswith('"NEXTPNR_BEL":'):
            info['bel'] = s.split(':', 1)[1].strip().strip(',').strip('"')
        elif s.startswith('"src":'):
            info['src'] = s
    flush()
