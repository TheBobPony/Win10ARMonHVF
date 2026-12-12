"""Win10ARMonHVF: replace files inside an existing ISO without rebuilding it.
replace(): the new file must not be bigger than the old one.
place():   put the file at a chosen spot on the disc.
"""
import struct, sys, os
SEC = 2048

def crc_itu(b):
    crc = 0
    for x in b:
        crc ^= x << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xffff if crc & 0x8000 else (crc << 1) & 0xffff
    return crc

class Iso:
    def __init__(s, path):
        s.f = open(path, 'r+b')
    def rd(s, lba, n=1):
        s.f.seek(lba * SEC); return bytearray(s.f.read(n * SEC))
    def wr(s, off, b):
        s.f.seek(off); s.f.write(b)

    # --- ISO9660 / Joliet
    def vds(s):
        out = []; lba = 16
        while True:
            d = s.rd(lba)
            if d[1:6] != b'CD001': break
            out.append((lba, d))
            if d[0] == 255: break
            lba += 1
        return out
    def iso_find(s, root_rec_off, path, joliet):
        rec = s._read_rec(root_rec_off)
        for i, comp in enumerate(path):
            found = None
            for roff, r in s._dir_entries(rec):
                nm = r['name']
                nm = nm.decode('utf-16be') if joliet else nm.decode('latin1')
                nm = nm.split(';')[0].rstrip('.')
                if nm.lower() == comp.lower(): found = (roff, r); break
            if not found: return None
            if i == len(path) - 1: return found
            rec = found[1]
        return None
    def _read_rec(s, off):
        s.f.seek(off); h = s.f.read(256); ln = h[0]
        ext, size = struct.unpack_from('<I', h, 2)[0], struct.unpack_from('<I', h, 10)[0]
        nl = h[32]
        return dict(off=off, extent=ext, size=size, flags=h[25], name=h[33:33+nl])
    def _dir_entries(s, dirrec):
        base = dirrec['extent'] * SEC; pos = 0
        while pos < dirrec['size']:
            s.f.seek(base + pos); ln = s.f.read(1)[0]
            if ln == 0:
                pos = (pos // SEC + 1) * SEC; continue
            r = s._read_rec(base + pos)
            if r['name'] not in (b'\0', b'\1'): yield base + pos, r
            pos += ln
    def iso_set_size(s, recoff, size):
        s.wr(recoff + 10, struct.pack('<I', size) + struct.pack('>I', size))

    # --- UDF
    def udf_init(s):
        avdp = s.rd(256); assert struct.unpack_from('<H', avdp, 0)[0] == 2, 'no UDF AVDP'
        ln, loc = struct.unpack_from('<II', avdp, 16)
        s.part_start = None; lvd = None
        for i in range(ln // SEC):
            d = s.rd(loc + i); tag = struct.unpack_from('<H', d, 0)[0]
            if tag == 5: s.part_start = struct.unpack_from('<I', d, 188)[0]
            if tag == 6: lvd = d
            if tag == 8: break
        fsd_lb = struct.unpack_from('<I', lvd, 248 + 4)[0]   # Location of the file set
        fsd = s.rd(s.part_start + fsd_lb); assert struct.unpack_from('<H', fsd, 0)[0] == 256
        s.root_icb = struct.unpack_from('<I', fsd, 400 + 4)[0]
    def _fe(s, lbn):
        lba = s.part_start + lbn; d = s.rd(lba)
        tag = struct.unpack_from('<H', d, 0)[0]
        assert tag in (261, 266), tag
        if tag == 261: info_off, lea_off, lad_off, ad0 = 56, 168, 172, 176
        else: info_off, lea_off, lad_off, ad0 = 56, 208, 212, 216
        lea, lad = struct.unpack_from('<II', d, lea_off)
        adtype = struct.unpack_from('<H', d, 34)[0] & 7
        return dict(lba=lba, d=d, tag=tag, info_off=info_off, lad_off=lad_off, ads=ad0 + lea, lad=lad, adtype=adtype,
                    size=struct.unpack_from('<Q', d, info_off)[0])
    def _extents(s, fe):
        out = []
        if fe['adtype'] == 0:
            for i in range(fe['lad'] // 8):
                l, p = struct.unpack_from('<II', fe['d'], fe['ads'] + 8*i); out.append((l & 0x3fffffff, p, l >> 30))
        elif fe['adtype'] == 1:
            for i in range(fe['lad'] // 16):
                l, p = struct.unpack_from('<II', fe['d'], fe['ads'] + 16*i); out.append((l & 0x3fffffff, p, l >> 30))
        else: raise ValueError('adtype %d' % fe['adtype'])
        return out
    def _read_file(s, fe):
        data = b''
        for l, p, t in s._extents(fe):
            s.f.seek((s.part_start + p) * SEC); data += s.f.read(l)
        return data[:fe['size']]
    def udf_find(s, path):
        fe = s._fe(s.root_icb)
        for comp in path:
            dd = s._read_file(fe); pos = 0; nxt = None
            while pos < len(dd):
                tag = struct.unpack_from('<H', dd, pos)[0]; assert tag == 257
                fchar = dd[pos+18]; lfi = dd[pos+19]
                icb_lbn = struct.unpack_from('<I', dd, pos+20+4)[0]
                liu = struct.unpack_from('<H', dd, pos+36)[0]
                nm = dd[pos+38+liu:pos+38+liu+lfi]
                name = ''
                if lfi:
                    name = nm[1:].decode('latin1') if nm[0] == 8 else nm[1:].decode('utf-16be')
                if not (fchar & 8) and name.lower() == comp.lower(): nxt = icb_lbn
                pos += (38 + liu + lfi + 3) & ~3
            if nxt is None: return None
            fe = s._fe(nxt)
        return fe
    def udf_set_size(s, fe, size):
        d = fe['d']; exts = s._extents(fe); adsz = 8 if fe['adtype'] == 0 else 16
        struct.pack_into('<Q', d, fe['info_off'], size)
        # Blocks used
        struct.pack_into('<Q', d, 64, (size + SEC - 1) // SEC)
        rem = size; n = 0
        for i, (l, p, t) in enumerate(exts):
            if rem <= 0: break
            nl = min(l, rem); rem -= nl
            struct.pack_into('<I', d, fe['ads'] + adsz*i, nl | (t << 30)); n += 1
        assert rem == 0, 'new file larger than old extents'
        for i in range(n, len(exts)):
            d[fe['ads'] + adsz*i: fe['ads'] + adsz*(i+1)] = b'\0' * adsz
        struct.pack_into('<I', d, fe['lad_off'], n * adsz)
        crclen = fe['ads'] - 16 + n * adsz
        struct.pack_into('<H', d, 10, crclen)
        struct.pack_into('<H', d, 8, crc_itu(d[16:16+crclen]))
        d[4] = sum(d[i] for i in range(16) if i != 4) & 0xff
        s.wr(fe['lba'] * SEC, d[:SEC])
        return [(p, min(l, size)) for l, p, t in exts]

def replace(iso_path, inner, src):
    s = Iso(iso_path); s.udf_init()
    path = [p for p in inner.split('/') if p]
    newsize = os.path.getsize(src)
    fe = s.udf_find(path); assert fe, 'UDF: not found ' + inner
    assert newsize <= fe['size'], '%s: new %d > old %d' % (inner, newsize, fe['size'])
    exts = s._extents(fe)
    # ISO9660 and Joliet entries
    recs = []
    for lba, d in s.vds():
        if d[0] in (1, 2):
            joliet = d[0] == 2 and d[88:91] in (b'%/@', b'%/C', b'%/E')
            if d[0] == 2 and not joliet: continue
            r = s.iso_find(lba * SEC + 156, path, joliet)
            if r: recs.append(r)   # Some discs only have UDF entries
    for roff, r in recs:
        assert r['extent'] == s.part_start + exts[0][1], 'ISO9660 and UDF extents differ (%d vs %d)' % (r['extent'], s.part_start + exts[0][1])
        assert r['size'] == fe['size']
    # Write the data
    contiguous = all(exts[i][1] + (exts[i][0] + SEC - 1)//SEC == exts[i+1][1] for i in range(len(exts)-1))
    assert contiguous, 'non-contiguous extents'
    with open(src, 'rb') as fh:
        s.f.seek((s.part_start + exts[0][1]) * SEC)
        while True:
            b = fh.read(16 << 20)
            if not b: break
            s.f.write(b)
    old = fe['size']
    if newsize < old:  # Clear the leftover space
        s.f.seek((s.part_start + exts[0][1]) * SEC + newsize); s.f.write(b'\0' * min(old - newsize, 64 << 20))
    for roff, r in recs: s.iso_set_size(roff, newsize)
    s.udf_set_size(fe, newsize)
    s.f.close()
    print('%s: %d -> %d bytes (%d ISO records, %d UDF extents)' % (inner, old, newsize, len(recs), len(exts)))

if __name__ == '__main__':
    replace(sys.argv[1], sys.argv[2], sys.argv[3])

def place(iso_path, inner, src, lbn, limit_lbn):
    """Write src as `inner`, starting at block `lbn` and ending before `limit_lbn` (UDF only)."""
    s = Iso(iso_path); s.udf_init()
    fe = s.udf_find([p for p in inner.split('/') if p]); assert fe and fe['adtype'] == 0
    size = os.path.getsize(src); nblk = (size + SEC - 1) // SEC
    assert lbn + nblk <= limit_lbn, 'does not fit'
    MAXL = 0x3FFFF800
    ads = []; rem = size; p = lbn
    while rem > 0:
        l = min(rem, MAXL); ads.append((l, p)); p += (l + SEC - 1) // SEC; rem -= l
    d = fe['d']; maxslots = (SEC - fe['ads']) // 8
    assert len(ads) <= maxslots
    for i in range(max(len(ads), fe['lad'] // 8)):
        d[fe['ads'] + 8*i: fe['ads'] + 8*i + 8] = struct.pack('<II', *ads[i]) if i < len(ads) else b'\0' * 8
    struct.pack_into('<I', d, fe['lad_off'], 8 * len(ads))
    struct.pack_into('<Q', d, fe['info_off'], size)
    struct.pack_into('<Q', d, 64, nblk)
    crclen = fe['ads'] - 16 + 8 * len(ads)
    struct.pack_into('<H', d, 10, crclen)
    struct.pack_into('<H', d, 8, crc_itu(d[16:16+crclen]))
    d[4] = sum(d[i] for i in range(16) if i != 4) & 0xff
    with open(src, 'rb') as fh:
        s.f.seek((s.part_start + lbn) * SEC)
        while True:
            b = fh.read(16 << 20)
            if not b: break
            s.f.write(b)
    s.wr(fe['lba'] * SEC, d[:SEC]); s.f.close()
    print('%s placed at lbn %d..%d (%d bytes, %d extents)' % (inner, lbn, lbn + nblk, size, len(ads)))
    return lbn + nblk
