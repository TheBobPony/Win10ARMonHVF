"""Win10ARMonHVF: add a setting to a BCD file without changing its size.
Usage: bcd_loadoptions.py --bool file {object-guid} element    (true/false setting)
       bcd_loadoptions.py file {object-guid} [element] [text]  (text setting)
"""
import struct, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from regf import Hive

class W(Hive):
    def cells(s):
        pos = 0x1000; end = 0x1000 + struct.unpack_from('<I', s.d, 0x28)[0]
        while pos < end:
            assert s.d[pos:pos+4] == b'hbin', hex(pos)
            bsz = struct.unpack_from('<I', s.d, pos + 8)[0]; c = pos + 0x20
            while c < pos + bsz:
                sz = struct.unpack_from('<i', s.d, c)[0]
                yield c, sz
                c += abs(sz)
            pos += bsz
    def alloc(s, n):
        need = (n + 4 + 7) & ~7
        for c, sz in s.cells():
            if sz > 0 and sz >= need:
                if sz - need >= 16:
                    struct.pack_into('<i', s.d, c, -need); struct.pack_into('<i', s.d, c + need, sz - need)
                else:
                    struct.pack_into('<i', s.d, c, -sz)
                s.d[c+4:c+abs(struct.unpack_from('<i', s.d, c)[0])] = b'\0' * (abs(struct.unpack_from('<i', s.d, c)[0]) - 4)
                return c - 0x1000          # Offset of the new cell
        raise MemoryError('no free cell of %d bytes' % need)
    def free(s, off):
        c = 0x1000 + off; sz = struct.unpack_from('<i', s.d, c)[0]
        if sz < 0: struct.pack_into('<i', s.d, c, -sz)

def add_string_element(path, objguid, elem, text, raw=None, vtype=1):
    h = W(path)
    el = h.find(['Objects', objguid, 'Elements'])
    subs = h.subkeys(el)
    if any(k['name'].lower() == elem.lower() for k in subs):
        print('element already present'); return
    sib = subs[0]; so = h.cell(sib['off'])
    sec = struct.unpack_from('<I', h.d, so + 0x2c)[0]
    # Value data
    data = raw if raw is not None else (text + '\0').encode('utf-16le')
    if len(data) <= 4:
        doff = struct.unpack('<I', data.ljust(4, b'\0'))[0]; dlen = len(data) | 0x80000000
    else:
        doff = h.alloc(len(data)); h.d[h.cell(doff):h.cell(doff) + len(data)] = data; dlen = len(data)
    # Value record
    vname = b'Element'
    vk = h.alloc(0x14 + len(vname)); v = h.cell(vk)
    h.d[v:v+2] = b'vk'
    struct.pack_into('<HIIIHH', h.d, v + 2, len(vname), dlen, doff, vtype, 1, 0)
    h.d[v+0x14:v+0x14+len(vname)] = vname
    # Value list
    vl = h.alloc(4); struct.pack_into('<I', h.d, h.cell(vl), vk)
    # Key record
    nm = elem.encode('latin1')
    nk = h.alloc(0x4c + len(nm)); o = h.cell(nk)
    h.d[o:o+0x4c] = h.d[so:so+0x4c]          # Copy a neighbour key's header
    struct.pack_into('<I', h.d, o + 0x10, el['off'])        # Parent key
    struct.pack_into('<IIIIII', h.d, o + 0x14, 0, 0, 0xffffffff, 0xffffffff, 1, vl)
    struct.pack_into('<I', h.d, o + 0x30, 0xffffffff)       # No class
    struct.pack_into('<IIIII', h.d, o + 0x34, 0, 0, len(vname) * 2, len(data), 0)
    struct.pack_into('<HH', h.d, o + 0x48, len(nm), 0)
    h.d[o+0x4c:o+0x4c+len(nm)] = nm
    flags = struct.unpack_from('<H', h.d, o + 2)[0] | 0x20
    struct.pack_into('<H', h.d, o + 2, flags)
    # One more user of the security record
    sk = h.cell(sec); assert h.d[sk:sk+2] == b'sk'
    struct.pack_into('<I', h.d, sk + 0x0c, struct.unpack_from('<I', h.d, sk + 0x0c)[0] + 1)
    # New sorted list of subkeys
    entries = sorted([(k['name'], k['off']) for k in subs] + [(elem, nk)], key=lambda x: x[0].upper())
    lo_old = el['sublist']; sig = bytes(h.d[h.cell(lo_old):h.cell(lo_old)+2])
    assert sig in (b'lf', b'lh')
    lf = h.alloc(4 + 8 * len(entries)); L = h.cell(lf)
    h.d[L:L+2] = sig; struct.pack_into('<H', h.d, L + 2, len(entries))
    for i, (n, off) in enumerate(entries):
        if sig == b'lf': hint = n.encode('latin1')[:4].ljust(4, b'\0')
        else:
            hv = 0
            for ch in n.upper(): hv = (hv * 37 + ord(ch)) & 0xffffffff
            hint = struct.pack('<I', hv)
        struct.pack_into('<I', h.d, L + 4 + 8*i, off); h.d[L+8+8*i:L+12+8*i] = hint
    po = h.cell(el['off'])
    struct.pack_into('<I', h.d, po + 0x14, len(entries)); struct.pack_into('<I', h.d, po + 0x1c, lf)
    h.free(lo_old)
    # Update sequence numbers and header checksum
    s1 = struct.unpack_from('<I', h.d, 4)[0] + 1
    struct.pack_into('<II', h.d, 4, s1, s1)
    struct.pack_into('<I', h.d, 0x1fc, 0)
    x = 0
    for i in range(127): x ^= struct.unpack_from('<I', h.d, 4*i)[0]
    struct.pack_into('<I', h.d, 0x1fc, x)
    open(path, 'wb').write(h.d)
    print('added %s=%r to %s in %s' % (elem, text if raw is None else raw.hex(), objguid, path))

def add_bool(path, objguid, elem, val=True):
    add_string_element(path, objguid, elem, None, raw=bytes([1 if val else 0]), vtype=3)

if __name__ == '__main__':
    if sys.argv[1] == '--bool':
        add_bool(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        add_string_element(sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else '12000030',
                           sys.argv[4] if len(sys.argv) > 4 else 'DISABLE_INTEGRITY_CHECKS')
