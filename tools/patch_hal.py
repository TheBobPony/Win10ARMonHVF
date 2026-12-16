"""Win10ARMonHVF: patch hal.dll from Windows 10 ARM64 builds 9834 and 14324-18267.
Builds 14324-18267: their GICv3 interrupt-controller driver expects secure
firmware to have set the controller up. Virtual machines have no such
firmware. Three fixes:
  probe:  accept a GICv3 without Security Extensions (otherwise boot hangs
          at the logo)
  percpu: also put SGIs/PPIs in Group 1 (GICR_IGROUPR0), as build 18348 does
  dist:   also put SPIs in Group 1 (GICD_IGROUPR)
Build 9834 (GICv2 only) needs a different one:
  psci:   use the PSCI 0.2 function IDs when the firmware reports PSCI 1.x,
          not only 0.x (otherwise HAL_INITIALIZATION_FAILED, 0x5C)
The places are found by code structure, not fixed offsets. percpu and dist
add small code caves at the end of .text. Builds 10586 and 18348 and later
need none of this.

Usage:  python3 patch_hal.py hal.dll hal-patched.dll
Exit codes: 0 patched, 3 already patched (copied unchanged), 4 not needed,
            5 error (nothing written)
"""
import struct, sys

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

# --- hal.dll (builds 14324-18267). Their GICv3 driver expects secure firmware
# to have set up the interrupt controller; VMs have none. Three fixes:
#   probe:  accept a GICv3 without Security Extensions (otherwise: hang at boot logo)
#   percpu: also put SGIs/PPIs in Group 1 (GICR_IGROUPR0), as build 18348 does
#   dist:   also put SPIs in Group 1 (GICD_IGROUPR)
# The last two go in small code caves at the end of .text. They are looked for
# only in HALs that use GICv3 system registers (9834 and 10586 support GICv2 only).
# Build 9834 needs a fourth fix instead:
#   psci:   it calls PSCI_VERSION and uses the PSCI 0.2 function IDs only when the
#           major version is 0, so on PSCI 1.x (QEMU) it has no CPU_ON and stops
#           with HAL_INITIALIZATION_FAILED. Use them for any version >= 0.2.
def hal_sites(d):
    W = lambda o: struct.unpack_from('<I', d, o)[0]
    def isb(w, o=None, want=None):     # a hook: branch to a cave that starts with the original store
        if (w & 0xfc000000) != 0x14000000 or o is None: return False
        off = (w & 0x3ffffff) << 2
        if off & 0x8000000: off -= 0x10000000
        t = o + off
        return 0 <= t < len(d) - 4 and want(W(t))
    def orig(o, want):                 # the store at o (or the one its hook moved): (word, hooked)
        w = W(o)
        if want(w): return w, False
        if isb(w, o, want):
            off = (w & 0x3ffffff) << 2
            return W(o + (off - 0x10000000 if off & 0x8000000 else off)), True
        return None, None
    def lit(o):                        # value loaded by ldr xT,<literal> at o, else None
        w = W(o)
        if (w & 0xff000000) != 0x58000000: return None
        t = o + (((w >> 5) & 0x7ffff) - (0x80000 if w & 0x800000 else 0)) * 4
        return struct.unpack_from('<Q', d, t)[0] if 0 <= t < len(d) - 8 else None
    st180 = lambda x: (x & 0xffc00000) == 0xb9000000 and (x >> 10) & 0xfff == 0x60
    streg = lambda x: (x & 0xffe0fc00) == 0xb8207800
    strro = lambda x: (x & 0xffe0fc00) == 0xb8206800      # str wT,[xN,xM]
    struxtw = lambda x: (x & 0xffe0fc00) == 0xb8204800    # str wT,[xN,wM,uxtw]
    out = {'probe': [], 'percpu': [], 'dist': [], 'psci': []}
    # psci: lsr wA,wB,#16 ; cbnz wA,.. ; uxth wA,wB ; cmp wA,#2 ; .. csel xD,xN,xM,hs
    #  ->   lsr wA,wB,#16 ; nop      ; uxth wA,wB ; cmp wB,#2 ; .. csel xD,xN,xM,ge
    for o in range(0x400, len(d) - 32, 4):
        w = W(o)
        if w & 0xfffffc00 != 0x53107c00: continue
        a, b = w & 31, (w >> 5) & 31
        if W(o + 8) != 0x53003c00 | b << 5 | a: continue
        n, c = W(o + 4), W(o + 12)
        done = n == 0xd503201f and c == 0x7100081f | b << 5
        if not done and (n & 0xff00001f != 0x35000000 | a or c != 0x7100081f | a << 5): continue
        cs = [o + 4*k for k in range(4, 8) if W(o + 4*k) & 0xffe0fc00 == (0x9a80a000 if done else 0x9a802000)]
        if cs: out['psci'].append((o, done, cs[0], b))
    gicv3 = any(W(o) & 0xffdff000 == 0xd518c000 for o in range(0x400, len(d) - 4, 4))  # mrs/msr ICC_*
    for o in range(0x400, len(d) - 64, 4) if gicv3 else ():
        w = W(o)
        # probe: mov xN,#0xffe8 (GICD_PIDR2) ... ldr w8,[x0,#4] ; tbnz w8,#10,+0xc
        if w == 0xb9400408 and W(o + 4) in (0x37500068, 0x14000003) \
                and any((W(o - 4*k) & 0xffffffe0) == 0xd29ffd00 for k in range(1, 5)):
            out['probe'].append((o + 4, W(o + 4) == 0x14000003))
        # percpu: str wA,[xB,#0x180] ; mrs xT,ICC_CTLR_EL1
        n = W(o + 4)
        if (n & 0xffffffe0) == 0xd538cc80 and (st180(w) or isb(w, o, st180)):
            out['percpu'].append((o, not st180(w), 'imm', n & 31))
        # percpu, builds 14324/14901: ldr xM,=0x10180 ... movn wV,#imm ; str wV,[xB,xM]  (GICR_ICENABLER0)
        ow, hk = orig(o, strro)
        if ow is not None:
            m = (ow >> 16) & 31
            if any(lit(o - 4*k) == 0x10180 and W(o - 4*k) & 31 == m for k in range(1, 7)) \
                    and any(W(o - 4*k) & 0xffe0001f == 0x12800000 | ow & 31 for k in range(1, 4)):
                out['percpu'].append((o, hk, 'reg', m))
        # dist: add wR,wI,#0x60 ... str wV,[xB,xR,lsl #2] ... add wX,wY,#0xc00
        if streg(w) or isb(w, o, streg):
            r = None
            for k in range(1, 5):
                a = W(o - 4*k)
                if (a & 0xfffffc00) == 0x11018000: r = a & 31; break
            if r is None or not any((W(o + 4*k) & 0xfffffc00) == 0x11300000 for k in range(1, 12)): continue
            if not streg(w) or (w >> 16) & 31 == r: out['dist'].append((o, not streg(w), 'lsl', r))
        # dist, build 14324: mov wI,#0x180 ... str wV,[xB,wI,uxtw] ... add wI,wI,#4  (GICD_ICENABLER loop)
        ow, hk = orig(o, struxtw)
        if ow is not None:
            m = (ow >> 16) & 31
            if any(W(o - 4*k) == 0x52803000 | m for k in range(1, 5)) \
                    and any(W(o + 4*k) == 0x11001000 | m << 5 | m for k in range(1, 4)):
                out['dist'].append((o, hk, 'uxtw', m))
    return out

def text_cave(d, off, size):
    """Find room for size bytes after the end of the code section holding file offset off."""
    e = struct.unpack_from('<I', d, 0x3c)[0]; nsec = struct.unpack_from('<H', d, e+6)[0]
    sh = e + 24 + struct.unpack_from('<H', d, e+20)[0]
    for i in range(nsec):
        h = sh + 40*i; vs, va, rs, rp = struct.unpack_from('<IIII', d, h + 8)
        if rp <= off < rp + rs:
            start = (vs + 3) & ~3
            if start + size > rs or any(d[rp + start:rp + start + size]): return None
            struct.pack_into('<I', d, h + 8, start + size)
            return rp + start, va - rp
    return None

def cmd_hal(src, dst):
    """Exit codes: 0 patched, 3 already patched, 4 not needed, 5 error."""
    d = bytearray(open(src, 'rb').read()); st = hal_sites(d)
    if any(len(v) > 1 for v in st.values()): print('ambiguous: %s' % {k: len(v) for k, v in st.items()}); return 5
    todo = [k for k, v in st.items() if v and not v[0][1]]
    if not any(st.values()): print('not needed'); return 4
    if not todo: open(dst, 'wb').write(d); print('already patched'); return 3
    B = lambda frm, to: 0x14000000 | (((to - frm) >> 2) & 0x3ffffff)
    for k in todo:
        o = st[k][0][0]; w = struct.unpack_from('<I', d, o)[0]
        if k == 'probe':
            struct.pack_into('<I', d, o, 0x14000003); continue
        if k == 'psci':
            cs, b = st[k][0][2], st[k][0][3]
            struct.pack_into('<I', d, o + 4, 0xd503201f); struct.pack_into('<I', d, o + 12, 0x7100081f | b << 5)
            struct.pack_into('<I', d, cs, struct.unpack_from('<I', d, cs)[0] | 0x8000); continue
        form, r = st[k][0][2], st[k][0][3]
        if form == 'imm':      # orig ; movn wT,#0 ; str wT,[xB,#0x80] ; b back
            code = [w, 0x12800000 | r, 0xb9008000 | ((w >> 5) & 31) << 5 | r]
        elif form == 'reg':    # orig ; movn wV,#0 ; sub xM,xM,#0x100 ; str wV,[xB,xM] ; add xM,xM,#0x100 ; b back
            code = [w, 0x12800000 | w & 31, 0xd1040000 | r << 5 | r, w, 0x91040000 | r << 5 | r]
        elif form == 'lsl':    # orig ; sub wR,wR,#0x40 ; str wV,[xB,xR,lsl #2] ; b back
            code = [w, 0x51010000 | r << 5 | r, w]
        else:                  # orig ; sub wI,wI,#0x100 ; str wV,[xB,wI,uxtw] ; add wI,wI,#0x100 ; b back
            code = [w, 0x51040000 | r << 5 | r, w, 0x11040000 | r << 5 | r]
        c = text_cave(d, o, 4 * (len(code) + 1))
        if not c: print('no room for code cave'); return 5
        co, delta = c
        code.append(B(co + 4*len(code) + delta, o + 4 + delta))
        for j, x in enumerate(code): struct.pack_into('<I', d, co + 4*j, x)
        struct.pack_into('<I', d, o, B(o + delta, co + delta))
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched: %s' % ', '.join(todo)); return 0

def main(argv):
    if len(argv) != 3:
        print(__doc__.strip()); return 2
    return cmd_hal(argv[1], argv[2])

if __name__ == '__main__':
    sys.exit(main(sys.argv))
