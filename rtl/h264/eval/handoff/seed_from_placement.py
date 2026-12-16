#!/usr/bin/env python3
"""Seed file for nextpnr's --placer-heap-seed from an earlier placement of a re-synthesised netlist.

    seed_from_placement.py OLD_placed.json NEW_placed_or_packed.json OUT.seed

A new synthesis renames every anonymous cell ($abc$..., $auto$...), so -o place-from (which needs every cell)
can't reuse an earlier placement. This keeps the earlier tile position of every cell whose name survived and
puts each other cell at the median position of its already-seeded neighbours (nets of fanout <= MAX_FANOUT),
layer by layer outwards. Output lines: cell<TAB>x<TAB>y (tile coordinates, as NEXTPNR_BEL "X<x>Y<y>/...").
Streams the JSON with a line parser (nextpnr's writer puts one item per line) to keep memory low.
"""
import re
import sys
from collections import defaultdict
from statistics import median

MAX_FANOUT = 64
CELL = re.compile(r'^        "((?:[^"\\]|\\.)*)": \{$')
BEL = re.compile(r'"NEXTPNR_BEL": "X(\d+)Y(\d+)/')
TYPE = re.compile(r'^          "type": "([^"]*)"')
CONN_START = re.compile(r'^          "connections": \{')
PORT = re.compile(r'^            "[^"]*": \[ ?(.*?) ?\]?,?$')


def scan(path, want_conn):
    """name -> (type, (x, y) or None, [bits])"""
    cells = {}
    in_cells = False
    name = None
    in_conn = False
    with open(path) as f:
        for line in f:
            if not in_cells:
                if line.startswith('      "cells": {'):
                    in_cells = True
                continue
            if line.startswith('      }'):
                break
            m = CELL.match(line)
            if m:
                name = m.group(1).encode().decode('unicode_escape')
                cells[name] = [None, None, []]
                in_conn = False
                continue
            if name is None:
                continue
            m = TYPE.match(line)
            if m:
                cells[name][0] = m.group(1)
                continue
            m = BEL.search(line)
            if m:
                cells[name][1] = (int(m.group(1)), int(m.group(2)))
                continue
            if want_conn:
                if CONN_START.match(line):
                    in_conn = True
                    continue
                if in_conn:
                    if line.startswith('          }'):
                        in_conn = False
                        continue
                    if line.startswith('            "'):
                        # the bit list may span several lines in some writers; nextpnr writes it on one line
                        cells[name][2].extend(int(b) for b in re.findall(r'(?<!")\b(\d+)\b(?!")', line.split(':', 1)[1]))
    return cells


def main():
    old_path, new_path, out_path = sys.argv[1:4]
    old = scan(old_path, False)
    new = scan(new_path, True)
    pos = {}
    for n, (t, _, _) in new.items():
        o = old.get(n)
        if o and o[1] is not None and o[0] == t:
            pos[n] = o[1]
    by_name = len(pos)
    net_cells = defaultdict(list)
    for n, (_, _, bits) in new.items():
        for b in set(bits):
            net_cells[b].append(n)
    nets = {b: c for b, c in net_cells.items() if 2 <= len(c) <= MAX_FANOUT}
    cell_nets = defaultdict(list)
    for b, cs in nets.items():
        for c in cs:
            cell_nets[c].append(b)
    layers = []
    while True:
        add = {}
        for n in new:
            if n in pos:
                continue
            xs, ys = [], []
            for b in cell_nets.get(n, ()):
                for c in nets[b]:
                    p = pos.get(c)
                    if p:
                        xs.append(p[0]); ys.append(p[1])
            if xs:
                add[n] = (int(round(median(xs))), int(round(median(ys))))
        if not add:
            break
        pos.update(add)
        layers.append(len(add))
    with open(out_path, 'w') as f:
        f.write(f'# seed from {old_path} for {new_path}: {by_name} by name, {sum(layers)} by neighbours '
                f'({layers}), {len(new) - len(pos)} unseeded of {len(new)}\n')
        for n in sorted(pos):
            f.write(f'{n}\t{pos[n][0]}\t{pos[n][1]}\n')
    print(f'{len(new)} cells: {by_name} by name, {sum(layers)} by neighbours in {len(layers)} layers {layers[:8]}, '
          f'{len(new) - len(pos)} unseeded')


if __name__ == '__main__':
    main()
