"""Win10ARMonHVF: patch pci.sys from Windows 10 ARM64 builds 9834 and 10586-18267.
MSI-X table writes use post-indexed stores, which Apple's hypervisor can't
emulate. They are replaced with two plain 64-bit stores. Build 18348 and
later need no change.

Usage:  python3 patch_pci.py pci.sys pci-patched.sys
Exit codes: 0 patched, 3 already patched (copied unchanged), 4 not needed,
            5 more than one pattern matches (nothing written)
"""
import struct, sys

P = lambda *w: struct.pack('<%dI' % len(w), *w)

# --- pci.sys (builds 14324-18267): MSI-X table writes use post-indexed stores,
# which Apple's hypervisor can't emulate. Replaced with two plain 64-bit stores.
FIXES = {
    'pci': [
        (P(0x52800089, 0xb86a6988, 0x51000529, 0xb8004548, 0x35ffffa9),
         P(0xf9400be8, 0xf9000148, 0xf9400fe8, 0xf9000548, 0xd503201f)),
        # 14324 (Server 2016 TP5; same loop, other registers)
        (P(0x5280008e, 0xb86d69e8, 0x510005ce, 0xb80045a8, 0x35ffffae),
         P(0xf9400be8, 0xf90001a8, 0xf9400fe8, 0xf90005a8, 0xd503201f)),
    ],
}

def pe_checksum(d):
    e = struct.unpack_from('<I', d, 0x3c)[0]; co = e + 24 + 64
    s = 0
    for i in range(0, len(d) - len(d) % 2, 2):
        if i == co or i == co + 2: continue
        s += d[i] | d[i+1] << 8
        s = (s & 0xffff) + (s >> 16)
    if len(d) % 2: s += d[-1]; s = (s & 0xffff) + (s >> 16)
    s = (s & 0xffff) + (s >> 16)
    return (s + len(d)) & 0xffffffff, co

# Build 9834 copies each MSI-X entry from a stack slot in loops of another shape:
#   mov wC,#4 ; sub wC,wC,#1 ; ldr w8,[x12,xD] ; str w8,[xD],#4 ; cbnz wC,-12
# where x12 = (sp + off) - xD. Each becomes
#   ldr x8,[sp,#off] ; str x8,[xD] ; ldr x8,[sp,#off+8] ; str x8,[xD,#8] ; nop
def pci_loops(d):
    """[(file offset, patched, D, off)] for each such loop."""
    W = lambda o: struct.unpack_from('<I', d, o)[0]
    def slot(o):              # off from: add x8,sp,#off ; sub x12,x8,xS  (shortly before o)
        for k in range(1, 40):
            if W(o - 4*k) & 0xffe0ffff == 0xcb00010c:
                x = W(o - 4*k - 4)
                return (x >> 10) & 0xfff if x & 0xffc003ff == 0x910003e8 else None
        return None
    out = []
    for o in range(0x400, len(d) - 20, 4):
        a = W(o)
        if a & 0xffffffe0 == 0x52800080:
            c = a & 31; dr = (W(o + 8) >> 16) & 31
            if W(o + 4) == 0x51000400 | c << 5 | c and W(o + 8) == 0xb8606988 | dr << 16 \
                    and W(o + 12) == 0xb8004408 | dr << 5 and W(o + 16) == 0x35ffffa0 | c:
                out.append((o, False, dr, slot(o)))
        elif a & 0xffc003ff == 0xf94003e8 and W(o + 16) == 0xd503201f:
            off = ((a >> 10) & 0xfff) * 8; dr = (W(o + 4) >> 5) & 31
            if W(o + 4) == 0xf9000008 | dr << 5 and W(o + 8) == a + (1 << 10) \
                    and W(o + 12) == 0xf9000408 | dr << 5 and slot(o) == off:
                out.append((o, True, dr, off))
    return out

def cmd_fix(kind, src, dst):
    """pci.sys. The patterns are alternatives: exactly one may match.
    Exit codes: 0 patched, 3 already patched, 4 not needed, 5 ambiguous."""
    d = bytearray(open(src, 'rb').read()); fixes = FIXES[kind]
    old = [(o, n) for o, n in fixes if d.count(o) == 1]; new = [n for o, n in fixes if d.count(n) == 1]
    if any(d.count(o) > 1 for o, n in fixes) or len(old) + len(new) > 1:
        print('ambiguous: %d pattern(s) match' % (len(old) + len(new))); return 5
    if new: open(dst, 'wb').write(d); print('already patched'); return 3
    if not old:
        lp = pci_loops(d); todo = [x for x in lp if not x[1]]
        if not lp: print('not needed'); return 4
        if not todo: open(dst, 'wb').write(d); print('already patched'); return 3
        if any(off is None or off % 8 for o, p, dr, off in todo): print('unexpected loop shape'); return 5
        for o, p, dr, off in todo:
            d[o:o+20] = struct.pack('<5I', 0xf94003e8 | (off // 8) << 10, 0xf9000008 | dr << 5,
                                    0xf94003e8 | (off // 8 + 1) << 10, 0xf9000408 | dr << 5, 0xd503201f)
        ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
        open(dst, 'wb').write(d); print('patched %d loops' % len(todo)); return 0
    o, n = old[0]; i = d.find(o); d[i:i+len(o)] = n
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched at file offset %#x' % i); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_fix('pci', argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
