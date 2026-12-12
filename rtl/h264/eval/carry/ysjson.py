"""Line-based reader for a yosys `write_json` netlist (one flattened top module).

json.load of the ~100 MB mode A netlist needs ~1.5 GB; this keeps only what the carry
analysis uses: per cell its type, src, INIT/other parameters and connections with
direction. Relies on write_json's fixed layout (one key per line, 8/10/12-space indents).
"""
import re

_kv = re.compile(r'^\s*"((?:[^"\\]|\\.)*)": (.*?),?$')


def _bits(s):
    s = s.strip().rstrip(",").strip()
    assert s.startswith("[") and s.endswith("]"), s
    out = []
    for t in s[1:-1].split(","):
        t = t.strip()
        if not t:
            continue
        out.append(t.strip('"') if t.startswith('"') else int(t))
    return out


def read_netnames(path, module, want_bits):
    """{bit: name} for the bits in want_bits: the shortest visible (hide_name 0) netname of
    `module` that holds the bit."""
    out, cur, sect, name, hidden = {}, None, None, None, 1
    with open(path) as f:
        for line in f:
            ind = len(line) - len(line.lstrip(" "))
            if ind == 4 and line.rstrip().endswith("{"):
                cur = _kv.match(line).group(1)
                continue
            if cur != module:
                continue
            if ind == 6:
                m = _kv.match(line)
                sect = m.group(1) if m else None
                continue
            if sect != "netnames":
                continue
            if ind == 8 and line.rstrip().endswith("{"):
                name = _kv.match(line).group(1)
                continue
            if ind == 10:
                m = _kv.match(line)
                if not m:
                    continue
                if m.group(1) == "hide_name":
                    hidden = int(m.group(2))
                elif m.group(1) == "bits" and not hidden:
                    for b in _bits(m.group(2)):
                        if b in want_bits and (b not in out or len(name) < len(out[b])):
                            out[b] = name
    return out


def read_top(path, top=None, keep_src=lambda t: True):
    """Return {cell: (type, src, params, {port: (dir, bits)})} of module `top` (default: the
    module carrying the `top` attribute, else the last one)."""
    mods, cur, cells = {}, None, None
    sect = sub = cname = None
    ctype = csrc = None
    params, dirs, conns = {}, {}, {}
    with open(path) as f:
        for line in f:
            ind = len(line) - len(line.lstrip(" "))
            if ind == 4 and line.rstrip().endswith("{"):
                cur = _kv.match(line).group(1)
                cells = mods.setdefault(cur, {"cells": {}, "top": False})
                sect = None
                continue
            if cur is None:
                continue
            if ind == 6:
                m = _kv.match(line)
                sect = m.group(1) if m else None
                continue
            if sect == "attributes" and ind == 8 and line.lstrip().startswith('"top"'):
                cells["top"] = True
                continue
            if sect != "cells":
                continue
            if ind == 8:
                if line.rstrip().endswith("{"):
                    cname = _kv.match(line).group(1)
                    ctype = csrc = None
                    params, dirs, conns = {}, {}, {}
                elif line.strip().startswith("}"):
                    cells["cells"][cname] = (ctype, csrc if keep_src(ctype) else None, params,
                                             {p: (dirs.get(p), b) for p, b in conns.items()})
                continue
            if ind == 10:
                m = _kv.match(line)
                if not m:
                    continue
                k, v = m.group(1), m.group(2)
                if k == "type":
                    ctype = v.strip('"')
                sub = k
                continue
            if ind == 12:
                m = _kv.match(line)
                if not m:
                    continue
                k, v = m.group(1), m.group(2)
                if sub == "attributes" and k == "src":
                    csrc = v.strip('"')
                elif sub == "parameters":
                    params[k] = v.strip('"')
                elif sub == "port_directions":
                    dirs[k] = v.strip('"')
                elif sub == "connections":
                    conns[k] = _bits(v)
    if top is None:
        tops = [m for m, d in mods.items() if d["top"]]
        top = tops[0] if tops else list(mods)[-1]
    return top, mods[top]["cells"]
