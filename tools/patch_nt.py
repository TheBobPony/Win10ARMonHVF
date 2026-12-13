"""Win10ARMonHVF: patch ntoskrnl.exe from Windows 10 ARM64.
Replaces an instruction Apple Silicon won't run (a store that writes back into
its own data register) with equivalent code:
    old: add x8,x10,#8 ; str x9,[x9,#16]! ; str x8,[x10],#16
    new: add x8,x9,#16 ; stp x8,x9,[x9,#8]  ; mov x9,x8
Builds 16176-18363 order these instructions differently from builds
19041-19045, and build 14324 uses other registers, so each has its own pattern.
After patching, the whole kernel is scanned to make sure no such instruction
is left.

Usage:  python3 patch_nt.py ntoskrnl.exe ntoskrnl-patched.exe
Exit codes: 0 patched, 3 already patched (copied unchanged), 4 not needed,
            5 unknown kernel (nothing written)
"""
import struct, sys, bisect

# --- Kernel patch: an instruction Apple Silicon won't run, replaced with equivalent code.
# Old: add x8,x10,#8 ; str x9,[x9,#16]! ; str x8,[x10],#16
# New: add x8,x9,#16 ; stp x8,x9,[x9,#8]  ; mov x9,x8
P = lambda *w: struct.pack('<%dI' % len(w), *w)

KERNEL = [
    # 19041-19045
    (P(0x9100212a, 0xf9000120, 0x528007eb, 0x91002148, 0xf8010d29, 0xf8010548),
     P(0x9100212a, 0xf9000120, 0x528007eb, 0x91004128, 0xa900a528, 0xaa0803e9)),
    # 16176-18363 (same loop, different order)
    (P(0x91002148, 0xf8010548, 0x5100056b, 0xf8010d29, 0x35ffff8b),
     P(0x91004128, 0xa900a528, 0x5100056b, 0xaa0803e9, 0x35ffff8b)),
    # 14324 (Server 2016 TP5; as above, other registers)
    (P(0x910021a8, 0xf80105a8, 0x51000529, 0xf8010d8c, 0x35ffff89),
     P(0x91004188, 0xa900b188, 0x51000529, 0xaa0803ec, 0x35ffff89)),
]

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

def sections(d):
    e = struct.unpack_from('<I', d, 0x3c)[0]
    if d[e:e+4] != b'PE\0\0': return None, []
    mach, nsec = struct.unpack_from('<HH', d, e+4)
    optsz = struct.unpack_from('<H', d, e+20)[0]
    sh = e + 24 + optsz; out = []
    for i in range(nsec):
        name, vsz, va, rsz, rptr = struct.unpack_from('<8sIIII', d, sh + 40*i)
        ch = struct.unpack_from('<I', d, sh + 40*i + 36)[0]
        out.append(dict(vsz=vsz, va=va, rsz=rsz, rptr=rptr, ch=ch))
    return mach, out

def func_ranges(d, secs):
    e = struct.unpack_from('<I', d, 0x3c)[0]
    magic = struct.unpack_from('<H', d, e+24)[0]
    dd = e + 24 + (112 if magic == 0x20b else 96)
    prva, psz = struct.unpack_from('<II', d, dd + 3*8)
    def r2o(rva):
        for s in secs:
            if s['va'] <= rva < s['va'] + max(s['vsz'], s['rsz']):
                o = rva - s['va']; return s['rptr'] + o if o < s['rsz'] else None
    po = r2o(prva) if prva else None
    out = []
    if po is None: return out
    for i in range(psz // 8):
        b, u = struct.unpack_from('<II', d, po + 8*i)
        if u & 3: ln = ((u >> 2) & 0x7ff) * 4
        else:
            xo = r2o(u)
            if xo is None: continue
            ln = (struct.unpack_from('<I', d, xo)[0] & 0x3ffff) * 4
        out.append((b, b + ln))
    return sorted(out)

def bad_instructions(d):
    """Count instructions Apple Silicon won't run (load/store that writes back into its own data register)."""
    mach, secs = sections(d)
    if mach != 0xAA64: return None
    fr = func_ranges(d, secs); starts = [a for a, _ in fr]
    data = set()                      # Skip data mixed into code
    for s in secs:
        if not s['ch'] & 0x20000000: continue
        size = min(s['vsz'] or s['rsz'], s['rsz'])
        for off in range(0, size - 3, 4):
            w = struct.unpack_from('<I', d, s['rptr'] + off)[0]; pc = s['va'] + off
            if (w & 0x3b000000) in (0x18000000, 0x1c000000):           # LDR (literal)
                imm = (w >> 5) & 0x7ffff
                if imm & 0x40000: imm -= 0x80000
                t = pc + imm * 4
                for k in range(4): data.add(t + 4 * k)
            elif (w & 0x9f000000) == 0x10000000:                         # ADR
                imm = ((w >> 5) & 0x7ffff) << 2 | (w >> 29) & 3
                if imm & 0x100000: imm -= 0x200000
                data.add(pc + imm)
    n = 0
    for s in secs:
        if not s['ch'] & 0x20000000: continue
        size = min(s['vsz'] or s['rsz'], s['rsz'])
        for off in range(0, size - 3, 4):
            w = struct.unpack_from('<I', d, s['rptr'] + off)[0]
            hit = False
            if (w & 0x3f200400) == 0x38000400 and (w >> 5) & 31 != 31 and w & 31 == (w >> 5) & 31: hit = True
            elif (w & 0x3a800000) == 0x28800000 and not (w >> 26) & 1 and (w >> 30) != 3 and (w >> 5) & 31 != 31 \
                    and (w & 31 == (w >> 5) & 31 or (w >> 10) & 31 == (w >> 5) & 31): hit = True
            if not hit: continue
            rva = s['va'] + off; i = bisect.bisect_right(starts, rva) - 1
            if i >= 0 and rva < fr[i][1] and rva not in data:
                b = struct.pack('<I', w)
                if all(0x20 <= x < 0x7f or x == 0 for x in b): continue      # Looks like text, not code
                n += 1
    return n

def cmd_kernel(src, dst):
    """Exit codes: 0 patched, 3 already patched, 4 not needed, 5 unknown kernel."""
    d = bytearray(open(src, 'rb').read())
    old = [(o, n) for o, n in KERNEL if d.count(o) == 1]
    if not old and any(d.count(n) == 1 for o, n in KERNEL) and not any(d.count(o) for o, n in KERNEL):
        open(dst, 'wb').write(d); print('already patched'); return 3
    if len(old) != 1:
        n = bad_instructions(d)
        if n is None: print('not an ARM64 kernel'); return 5
        if n == 0: print('kernel has no problem instructions'); return 4
        print('%d problem instruction(s) at unrecognised location(s)' % n); return 5
    OLD, NEW = old[0]
    i = d.find(OLD); d[i:i+len(OLD)] = NEW
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    if bad_instructions(d) != 0: print('problem instructions remain after patching'); return 5
    open(dst, 'wb').write(d); print('patched at file offset %#x' % i); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_kernel(argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
