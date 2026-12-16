#!/usr/bin/env python3
"""sinks.py <cellbels output for b.txp.l?.[ms]>: the OLOGIC pins the TX uses, as fasmtrace.py input."""
import re
import sys
for line in open(sys.argv[1]):
    t, bel, name = line.split()
    m = re.match(r'X(\d+)Y(\d+)/OLOGIC_X0Y(\d)', bel)
    pins = ['D%d' % i for i in range(1, 9)] if name.endswith('.m') else ['D3', 'D4']
    for p in pins + ['RST']:
        print(m.group(1), m.group(2), m.group(3), p, name)
