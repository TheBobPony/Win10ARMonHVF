"""Win10ARMonHVF: patch winload.efi from Windows 10 ARM64 builds 9834 and 10586.
These set SCTLR_EL1 to 0x519d (9834) or 0x511d (10586), which leave out the
bits that are fixed at 1 on the ARMv8.0 CPUs they were written for. Apple
Silicon implements them, so PAN stays on (the kernel then can't touch user memory and hangs at
the boot logo) and exception entry and exit stop synchronising context.
The patch makes them use 0x30d0591d, the value build 14324 uses. Other builds
need no change.

Usage:  python3 patch_winload.py winload.efi winload-patched.efi
Exit codes: 0 patched, 3 already patched (copied unchanged), 4 not needed,
            5 only part of the pattern matches (nothing written)
"""
import struct, sys

P = lambda *w: struct.pack('<%dI' % len(w), *w)

# mov x3,#0x511d -> mov x3,#0x591d (adds EOS)
MOV_OLD, MOV_NEW = P(0xd28a23a3), P(0xd28b23a3)
# The function that writes x3 to SCTLR_EL1 clears bits 0, 2 and 12 of the
# old value three times over. The three repeated ANDs become ORRs that set
# TSCXT, EIS+SPAN and nTLSMD+LSMAOE in x3.
FUNC_OLD = P(0xd5381004, 0xd28200a5, 0x8a250084, 0x927df084, 0x927ff884, 0x9273f884, 0x927df884, 0xd5181004)
FUNC_NEW = P(0xd5381004, 0xd28200a5, 0x8a250084, 0x927df084, 0xb26c0063, 0xb26a0463, 0xb2640463, 0xd5181004)
# Build 9834 writes SCTLR_EL1 directly (0x519d, same problem):
#   mov x8,#0 ; tlbi vmalle1 ; dsb sy ; isb ; mov x8,#0x519d ; msr SCTLR_EL1,x8
# The first mov only feeds tlbi's unused operand, so the two movs become
#   movz x8,#0x591d ... movk x8,#0x30d0,lsl #16   (0x30d0591d)
B9834_OLD = P(0xd2800008, 0xd5088708, 0xd5033f9f, 0xd5033fdf, 0xd28a33a8, 0xd5181008)
B9834_NEW = P(0xd28b23a8, 0xd5088708, 0xd5033f9f, 0xd5033fdf, 0xf2a61a08, 0xd5181008)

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

def count(d, p):  # aligned matches only
    return sum(1 for i in range(0, len(d) - len(p) + 1, 4) if d[i:i+len(p)] == p)

def find(d, p):
    return next(i for i in range(0, len(d) - len(p) + 1, 4) if d[i:i+len(p)] == p)

def cmd_winload(src, dst):
    """Exit codes: 0 patched, 3 already patched, 4 not needed, 5 partial match."""
    d = bytearray(open(src, 'rb').read())
    o9, n9 = count(d, B9834_OLD), count(d, B9834_NEW)
    if (o9, n9) == (0, 1): open(dst, 'wb').write(d); print('already patched'); return 3
    if (o9, n9) == (1, 0):
        i = find(d, B9834_OLD); d[i:i+len(B9834_OLD)] = B9834_NEW
        ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
        open(dst, 'wb').write(d); print('patched at file offset %#x' % i); return 0
    if o9 or n9: print('unexpected: pattern counts %r' % ((o9, n9),)); return 5
    old = (count(d, MOV_OLD), count(d, FUNC_OLD)); new = (count(d, MOV_NEW), count(d, FUNC_NEW))
    if new == (1, 1) and old == (0, 0): open(dst, 'wb').write(d); print('already patched'); return 3
    if old[0] == 0: print('not needed'); return 4
    if old != (1, 1) or new != (0, 0): print('unexpected: pattern counts %r %r' % (old, new)); return 5
    i, j = find(d, MOV_OLD), find(d, FUNC_OLD)
    d[i:i+4] = MOV_NEW; d[j:j+len(FUNC_OLD)] = FUNC_NEW
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched at file offsets %#x and %#x' % (i, j)); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_winload(argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
