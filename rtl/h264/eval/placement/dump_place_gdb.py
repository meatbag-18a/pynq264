# gdb Python: write "cell<TAB>tile<TAB>bel index" for every placed cell of the Context in the selected frame.
# Used by dump.sh (breakpoint in write_json_file after a reload run), and for core files of a hung run
# (select the frame that has `ctx` first). Output path: env DUMP_OUT.
import os
import gdb
OUT = os.environ['DUMP_OUT']
ctx = gdb.parse_and_eval('ctx')
inf = gdb.selected_inferior()
CI_PP = gdb.lookup_type('nextpnr_himbaechel::CellInfo').pointer().pointer()
def raw_ptr(up):  # std::unique_ptr<CellInfo> holds just the pointer (its debug type has no fields here)
    return up.address.cast(CI_PP).dereference()
def cxx_str(sp):
    s = sp.dereference()
    p = s['_M_dataplus']['_M_p']; n = int(s['_M_string_length'])
    return inf.read_memory(p, n).tobytes().decode()
s0 = ctx['idstring_idx_to_str']['_M_impl']['_M_start']
ent = ctx['cells']['entries']['_M_impl']
e0, e1 = ent['_M_start'], ent['_M_finish']
placed = unplaced = 0
with open(OUT, 'w') as f:
    for i in range(int(e1 - e0)):
        e = (e0 + i).dereference()['udata']
        ci = raw_ptr(e['second']).dereference()
        bel = ci['bel']; t = int(bel['tile']); k = int(bel['index'])
        if t < 0:
            unplaced += 1; continue
        f.write('%s\t%d\t%d\n' % (cxx_str((s0 + int(e['first']['index'])).dereference()), t, k)); placed += 1
print('cells placed %d unplaced %d -> %s' % (placed, unplaced, OUT))
