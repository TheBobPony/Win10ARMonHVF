"""Win10ARMonHVF: patch pci.sys from Windows 10 ARM64 builds 14324-18267.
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

def cmd_fix(kind, src, dst):
    """pci.sys. The patterns are alternatives: exactly one may match.
    Exit codes: 0 patched, 3 already patched, 4 not needed, 5 ambiguous."""
    d = bytearray(open(src, 'rb').read()); fixes = FIXES[kind]
    old = [(o, n) for o, n in fixes if d.count(o) == 1]; new = [n for o, n in fixes if d.count(n) == 1]
    if any(d.count(o) > 1 for o, n in fixes) or len(old) + len(new) > 1:
        print('ambiguous: %d pattern(s) match' % (len(old) + len(new))); return 5
    if new: open(dst, 'wb').write(d); print('already patched'); return 3
    if not old: print('not needed'); return 4
    o, n = old[0]; i = d.find(o); d[i:i+len(o)] = n
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched at file offset %#x' % i); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_fix('pci', argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
