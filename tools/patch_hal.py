"""Win10ARMonHVF: patch hal.dll from Windows 10 ARM64 builds 16176-18267.
Their GICv3 interrupt-controller driver expects secure firmware to have set
the controller up. Virtual machines have no such firmware. Three fixes:
  probe:  accept a GICv3 without Security Extensions (otherwise boot hangs
          at the logo)
  percpu: also put SGIs/PPIs in Group 1 (GICR_IGROUPR0), as build 18348 does
  dist:   also put SPIs in Group 1 (GICD_IGROUPR)
The places are found by code structure, not fixed offsets. The last two add
small code caves at the end of .text. Build 18348 and later need none of this.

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

# --- hal.dll (builds 16176-18267). Their GICv3 driver expects secure firmware
# to have set up the interrupt controller; VMs have none. Three fixes:
#   probe:  accept a GICv3 without Security Extensions (otherwise: hang at boot logo)
#   percpu: also put SGIs/PPIs in Group 1 (GICR_IGROUPR0), as build 18348 does
#   dist:   also put SPIs in Group 1 (GICD_IGROUPR)
# The last two go in small code caves at the end of .text.
def hal_sites(d):
    W = lambda o: struct.unpack_from('<I', d, o)[0]
    def isb(w, o=None, want=None):     # a hook: branch to a cave that starts with the original store
        if (w & 0xfc000000) != 0x14000000 or o is None: return False
        off = (w & 0x3ffffff) << 2
        if off & 0x8000000: off -= 0x10000000
        t = o + off
        return 0 <= t < len(d) - 4 and want(W(t))
    st180 = lambda x: (x & 0xffc00000) == 0xb9000000 and (x >> 10) & 0xfff == 0x60
    streg = lambda x: (x & 0xffe0fc00) == 0xb8207800
    out = {'probe': [], 'percpu': [], 'dist': []}
    for o in range(0x400, len(d) - 64, 4):
        w = W(o)
        # probe: mov xN,#0xffe8 (GICD_PIDR2) ... ldr w8,[x0,#4] ; tbnz w8,#10,+0xc
        if w == 0xb9400408 and W(o + 4) in (0x37500068, 0x14000003) \
                and any((W(o - 4*k) & 0xffffffe0) == 0xd29ffd00 for k in range(1, 5)):
            out['probe'].append((o + 4, W(o + 4) == 0x14000003))
        # percpu: str wA,[xB,#0x180] ; mrs xT,ICC_CTLR_EL1
        n = W(o + 4)
        if (n & 0xffffffe0) == 0xd538cc80 and (st180(w) or isb(w, o, st180)):
            out['percpu'].append((o, not st180(w), n & 31))
        # dist: add wR,wI,#0x60 ... str wV,[xB,xR,lsl #2] ... add wX,wY,#0xc00
        if streg(w) or isb(w, o, streg):
            r = None
            for k in range(1, 5):
                a = W(o - 4*k)
                if (a & 0xfffffc00) == 0x11018000: r = a & 31; break
            if r is None or not any((W(o + 4*k) & 0xfffffc00) == 0x11300000 for k in range(1, 12)): continue
            if not streg(w) or (w >> 16) & 31 == r: out['dist'].append((o, not streg(w), r))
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
        if k == 'percpu':      # orig ; movn wT,#0 ; str wT,[xB,#0x80] ; b back
            t = st[k][0][2]; b = (w >> 5) & 31
            code = [w, 0x12800000 | t, 0xb9008000 | b << 5 | t]
        else:                  # orig ; sub wR,wR,#0x40 ; str wV,[xB,xR,lsl #2] ; b back
            r = st[k][0][2]
            code = [w, 0x51010000 | r << 5 | r, w]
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
