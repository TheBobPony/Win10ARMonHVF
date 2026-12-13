"""Win10ARMonHVF: patch pci.sys from Windows 10 ARM64 builds 16176-18267.
MSI-X table writes use post-indexed stores, which Apple's hypervisor can't
emulate. They are replaced with two plain 64-bit stores. Build 18348 and
later need no change.

Usage:  python3 patch_pci.py pci.sys pci-patched.sys
Exit codes: 0 patched, 3 already patched (copied unchanged), 4 not needed,
            5 only partly matches (nothing written)
"""
import struct, sys

P = lambda *w: struct.pack('<%dI' % len(w), *w)

# --- pci.sys (builds 16176-18267): MSI-X table writes use post-indexed stores,
# which Apple's hypervisor can't emulate. Replaced with two plain 64-bit stores.
FIXES = {
    'pci': [
        (P(0x52800089, 0xb86a6988, 0x51000529, 0xb8004548, 0x35ffffa9),
         P(0xf9400be8, 0xf9000148, 0xf9400fe8, 0xf9000548, 0xd503201f)),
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

def cmd_fix(kind, src, dst):
    """pci.sys. Exit codes: 0 patched, 3 already patched, 4 not needed, 5 partly matches."""
    d = bytearray(open(src, 'rb').read()); fixes = FIXES[kind]
    old = sum(d.count(o) == 1 for o, n in fixes); new = sum(d.count(n) == 1 for o, n in fixes)
    if new == len(fixes) and old == 0: open(dst, 'wb').write(d); print('already patched'); return 3
    if old == 0 and new == 0: print('not needed'); return 4
    if old != len(fixes): print('only %d of %d patterns found' % (old + new, len(fixes))); return 5
    for o, n in fixes:
        i = d.find(o); d[i:i+len(o)] = n
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched %d place(s)' % len(fixes)); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_fix('pci', argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
