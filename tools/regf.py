"""Win10ARMonHVF: small reader for registry hive files such as BCD.
Usage: regf.py file  (prints every key and value)
"""
import struct, sys
class Hive:
    def __init__(s, path):
        s.path = path; s.d = bytearray(open(path,'rb').read())
        assert s.d[:4] == b'regf'
        s.root = struct.unpack_from('<I', s.d, 0x24)[0]
    def cell(s, off):  # File offset of a cell's data
        return 0x1000 + off + 4
    def nk(s, off):
        o = s.cell(off); d = s.d
        assert d[o:o+2] == b'nk', d[o:o+2]
        flags = struct.unpack_from('<H', d, o+2)[0]
        nsub = struct.unpack_from('<I', d, o+0x14)[0]
        sublist = struct.unpack_from('<I', d, o+0x1c)[0]
        nval = struct.unpack_from('<I', d, o+0x24)[0]
        vlist = struct.unpack_from('<I', d, o+0x28)[0]
        nlen = struct.unpack_from('<H', d, o+0x48)[0]
        name = bytes(d[o+0x4c:o+0x4c+nlen])
        name = name.decode('latin1') if flags & 0x20 else name.decode('utf-16le')
        return dict(off=off, name=name, nsub=nsub, sublist=sublist, nval=nval, vlist=vlist)
    def subkeys(s, k):
        if not k['nsub']: return []
        return [s.nk(x) for x in s._list(k['sublist'])]
    def _list(s, off):
        o = s.cell(off); sig = bytes(s.d[o:o+2]); n = struct.unpack_from('<H', s.d, o+2)[0]
        if sig in (b'lf', b'lh'): return [struct.unpack_from('<I', s.d, o+4+8*i)[0] for i in range(n)]
        if sig == b'li': return [struct.unpack_from('<I', s.d, o+4+4*i)[0] for i in range(n)]
        if sig == b'ri':
            out = []
            for i in range(n): out += s._list(struct.unpack_from('<I', s.d, o+4+4*i)[0])
            return out
        raise ValueError(sig)
    def values(s, k):
        out = []
        if not k['nval']: return out
        lo = s.cell(k['vlist'])
        for i in range(k['nval']):
            vo = s.cell(struct.unpack_from('<I', s.d, lo+4*i)[0])
            nlen, dlen, doff, typ, flags = struct.unpack_from('<HIIIH', s.d, vo+2)
            name = bytes(s.d[vo+0x14:vo+0x14+nlen]).decode('latin1' if flags & 1 else 'utf-16le')
            if dlen & 0x80000000: data = bytes(s.d[vo+8:vo+8+(dlen & 0x7fffffff)]); dabs = vo+8
            else: dabs = s.cell(doff); data = bytes(s.d[dabs:dabs+dlen])
            out.append(dict(name=name, type=typ, data=data, dabs=dabs, vabs=vo))
        return out
    def find(s, path):
        k = s.nk(s.root)
        for p in path:
            k = next(x for x in s.subkeys(k) if x['name'].lower() == p.lower())
        return k
    def dump(s, k=None, ind=0):
        k = k or s.nk(s.root)
        print(' '*ind + k['name'])
        for v in s.values(k):
            dd = v['data']
            show = dd.decode('utf-16le', 'replace').rstrip('\0') if v['type'] in (1, 7) else dd.hex()
            print(' '*ind + '  - %s (t%d) = %s' % (v['name'], v['type'], show[:80]))
        for sk in s.subkeys(k): s.dump(sk, ind+2)
if __name__ == '__main__':
    Hive(sys.argv[1]).dump()
