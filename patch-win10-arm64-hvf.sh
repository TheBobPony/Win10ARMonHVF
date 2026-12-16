#!/bin/bash
# Win10ARMonHVF: Windows 10 ARM64 on Apple Hypervisor Framework
# patch-win10-arm64-hvf.sh
#
# Patches a Windows 10 ARM64 ISO so it installs in VMs that use Apple's
# Hypervisor Framework (UTM, QEMU, Parallels, VMware Fusion).
#
# The problem: builds 19041-19045 have one kernel instruction that Apple Silicon
# won't run, so Setup crashes with SYSTEM_THREAD_EXCEPTION_NOT_HANDLED.
# Older builds (14324-18363, including 14901, including releases 1709, 1803, 1809 and 1909) have the
# same instruction. Up to 1809 they also need hal.dll and pci.sys fixes, or they
# hang at the boot logo.
# Build 10586 has no problem instruction in its kernel. It needs pci.sys and
# winload.efi fixes, and its 32-bit ARM support turned off.
# Build 9834 (Windows PE only) needs hal.dll, pci.sys and winload.efi fixes.
# Each fix is applied only where the file needs it.
#
# What it does:
#   1. Replaces that instruction with an equivalent one in every kernel on the ISO
#      (and fixes hal.dll, pci.sys and winload.efi where needed).
#   2. Turns on advancedoptions so the Startup Settings menu appears at every boot.
#   3. Builds a new ISO. The original is not changed.
#
# At every boot, press 7 (Disable driver signature enforcement) in Startup Settings.
#
# Usage: ./patch-win10-arm64-hvf.sh [input.iso] [output.iso]
#        ./patch-win10-arm64-hvf.sh install.wim [output.wim]   (patches just the image)
# Needs: macOS, python3, wimlib (brew install wimlib)

set -euo pipefail
export WIMLIB_IMAGEX_IGNORE_CASE=1   # Paths in images differ in case between builds (drivers vs Drivers)

MIN_BUILD=19041
MAX_BUILD=19570
EXTRA_BUILDS=" 9834 10586 14324 14901 16176 16296 16299 17133 17134 17760 17763 18267 18348 18362 18363 "   # Also supported (tested) outside the range
NO_KERNEL_FIX=" 9834 10586 "   # Builds whose kernel needs no change (other files do)

# --- UI helpers
if [[ -t 1 ]]; then B=$'\e[1m'; R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'; else B= R= G= Y= C= N=; fi
say()   { printf '%s\n' "$*"; }
step()  { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
ok()    { printf '    %s✔%s %s\n' "$G" "$N" "$*"; }
warn()  { printf '%s!  %s%s\n' "$Y$B" "$*" "$N"; }
die()   { printf '\n%s✘  %s%s\n' "$R$B" "$*" "$N" >&2; exit 1; }
ask_yn() { # ask_yn "question" y|n
    local q=$1 def=${2:-n} a hint='[y/N]'; [[ $def == y ]] && hint='[Y/n]'
    while true; do
        read -r -p "$q $hint " a || exit 1
        a=${a:-$def}
        case $a in [Yy]|[Yy][Ee][Ss]) return 0;; [Nn]|[Nn][Oo]) return 1;; esac
    done
}
clean_path() { # Clean up a dragged-in path
    local p=$1
    p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
    if [[ $p == \'*\' || $p == \"*\" ]]; then p=${p:1:${#p}-2}; else p=$(printf '%s' "$p" | sed -E 's/\\(.)/\1/g'); fi
    [[ $p == "~/"* ]] && p="$HOME/${p:2}"
    printf '%s' "$p"
}
abspath() { local d; d=$(cd "$(dirname "$1")" && pwd -P); printf '%s/%s' "$d" "$(basename "$1")"; }
human() { awk -v b="$1" 'BEGIN{ split("B KB MB GB TB",u," "); i=1; while (b>=1024 && i<5){b/=1024;i++}; printf "%.1f %s", b, u[i] }'; }

# --- Cleanup
WORK= MNT=
cleanup() {
    local rc=$?
    if [[ -n $MNT ]]; then hdiutil detach -quiet "$MNT" 2>/dev/null || hdiutil detach -force -quiet "$MNT" 2>/dev/null || true; fi
    [[ -n $WORK && -d $WORK ]] && rm -rf "$WORK"
    [[ -n ${CAFF_PID:-} ]] && kill "$CAFF_PID" 2>/dev/null || true
    if (( rc != 0 )); then printf '\n%sStopped. Temporary files were removed; your original file was not changed.%s\n' "$Y" "$N" >&2; fi
}
trap cleanup EXIT
trap 'printf "\n%s✘  Unexpected error on line %s (exit code %s).%s\n" "$R$B" "$LINENO" "$?" "$N" >&2' ERR
trap 'exit 130' INT TERM

# --- Banner and requirements
say "${B}Win10ARMonHVF: Windows 10 ARM64 on Apple Hypervisor Framework${N}"
say "Fixes the SYSTEM_THREAD_EXCEPTION_NOT_HANDLED blue screen during Setup on Apple Hypervisor."
say "Supported: Windows 10 builds ${MIN_BUILD}–${MAX_BUILD} (20H1, 20H2, 21H1, 21H2, 22H2, LTSC 2021),"
say "plus older builds$(echo "$EXTRA_BUILDS" | sed 's/ \([0-9]\)/, \1/g; s/^,//; s/ *$//')."

[[ $(uname -s) == Darwin ]] || die "This script runs on macOS only."

step "Checking required tools"
command -v hdiutil >/dev/null || die "hdiutil not found (it ships with macOS)."
if ! command -v python3 >/dev/null || ! python3 -c 'import sys; assert sys.version_info >= (3, 6)' 2>/dev/null; then
    die "python3 (3.6+) is required. Install it with:  xcode-select --install   or   brew install python"
fi
ok "python3 $(python3 -c 'import platform; print(platform.python_version())')"
if ! command -v wimlib-imagex >/dev/null; then
    warn "wimlib (wimlib-imagex) is required to edit Windows image (.wim/.esd) files and isn't installed."
    if command -v brew >/dev/null; then
        if ask_yn "Install it now with 'brew install wimlib'?" y; then brew install wimlib || die "brew install wimlib failed."
        else die "wimlib is required. Install it with: brew install wimlib"; fi
    else
        die "Install Homebrew (https://brew.sh) and then run: brew install wimlib"
    fi
fi
ok "$(wimlib-imagex --version 2>/dev/null | head -1)"

# --- Input ISO
step "Choose your Windows 10 ARM64 ISO"
ISO=${1:-}
while true; do
    if [[ -z $ISO ]]; then
        say "Drag the .iso file (or an install.wim / install.esd) into this window (or type/paste its path), then press Return:"
        read -r -p "> " ISO || exit 1
    fi
    ISO=$(clean_path "$ISO")
    if [[ -f $ISO ]]; then ISO=$(abspath "$ISO"); break; fi
    warn "File not found: $ISO"; ISO=
done
ok "$ISO ($(human "$(stat -L -f %z "$ISO")"))"
# A bare install image (.wim/.esd) is patched on its own: no ISO is built
MODE=iso; EXT=iso
case $(printf '%s' "${ISO##*.}" | tr 'A-Z' 'a-z') in wim|esd) MODE=wim; EXT=wim ;; esac

# --- Output file
base=$(basename "$ISO"); base=${base%.*}
DEF_OUT="$(dirname "$ISO")/${base}-HVF-patched.$EXT"
OUT=${2:-}
if [[ -z $OUT ]]; then
    say "Where should the patched $( [[ $MODE == iso ]] && echo ISO || echo image ) be saved? Press Return for:"
    say "  $DEF_OUT"
    read -r -p "> " OUT || exit 1
fi
OUT=$(clean_path "${OUT:-$DEF_OUT}")
[[ -d $OUT ]] && OUT="$OUT/${base}-HVF-patched.$EXT"
[[ $OUT == *.$EXT ]] || OUT="$OUT.$EXT"
mkdir -p "$(dirname "$OUT")" 2>/dev/null || die "Can't create folder $(dirname "$OUT")"
[[ -w $(dirname "$OUT") ]] || die "Folder isn't writable: $(dirname "$OUT")"
OUT=$(abspath "$OUT")
[[ $OUT == "$ISO" ]] && die "The output can't be the same file as the input."
if [[ -e $OUT ]]; then ask_yn "$OUT already exists. Overwrite it?" n || die "Choose a different output name."; fi
ok "Output: $OUT"

# --- Work folder and disk space
WORK=$(mktemp -d "$(dirname "$OUT")/.win10armonhvf.XXXXXX") || die "Can't create a work folder next to the output."
MNT="$WORK/src"; mkdir -p "$MNT" "$WORK/media" "$WORK/k"
ISO_SZ=$(stat -L -f %z "$ISO")
NEED=$(( ISO_SZ * 9 / 2 ))
FREE=$(( $(df -k "$WORK" | awk 'NR==2{print $4}') * 1024 ))
if (( FREE < NEED )); then
    warn "About $(human $NEED) of free space is needed on that disk; only $(human $FREE) is free."
    ask_yn "Continue anyway?" n || die "Free up space or pick an output folder on another disk."
fi

# Keep the Mac awake
caffeinate -i -w $$ >/dev/null 2>&1 & CAFF_PID=$!

# --- Python helper
PY="$WORK/helper.py"
cat > "$PY" <<'PYEOF'
import struct, sys, os, bisect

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

# --- pci.sys (builds 9834 and 10586-18267): MSI-X table writes use post-indexed stores,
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

# --- winload.efi (builds 9834 and 10586): sets SCTLR_EL1 to 0x519d/0x511d, leaving out the bits that
# are fixed at 1 on ARMv8.0. Apple Silicon implements them, so PAN stays on and the
# kernel hangs at the boot logo. Makes it 0x30d0591d, the value build 14324 uses:
# mov x3,#0x511d -> #0x591d, and three repeated ANDs in the function that writes
# SCTLR_EL1 become ORRs that set the rest (TSCXT, EIS, SPAN, nTLSMD, LSMAOE).
WL_MOV = (P(0xd28a23a3), P(0xd28b23a3))
WL_FUNC = (P(0xd5381004, 0xd28200a5, 0x8a250084, 0x927df084, 0x927ff884, 0x9273f884, 0x927df884, 0xd5181004),
           P(0xd5381004, 0xd28200a5, 0x8a250084, 0x927df084, 0xb26c0063, 0xb26a0463, 0xb2640463, 0xd5181004))
# Build 9834 writes SCTLR_EL1 directly (0x519d, same problem):
#   mov x8,#0 ; tlbi vmalle1 ; dsb sy ; isb ; mov x8,#0x519d ; msr SCTLR_EL1,x8
# The first mov only feeds tlbi's unused operand, so the two movs become
#   movz x8,#0x591d ... movk x8,#0x30d0,lsl #16   (0x30d0591d)
WL_9834 = (P(0xd2800008, 0xd5088708, 0xd5033f9f, 0xd5033fdf, 0xd28a33a8, 0xd5181008),
           P(0xd28b23a8, 0xd5088708, 0xd5033f9f, 0xd5033fdf, 0xf2a61a08, 0xd5181008))

def cmd_winload(src, dst):
    """Exit codes: 0 patched, 3 already patched, 4 not needed, 5 partial match."""
    d = bytearray(open(src, 'rb').read())
    hits = lambda p: [i for i in range(0, len(d) - len(p) + 1, 4) if d[i:i+len(p)] == p]
    o9, n9 = hits(WL_9834[0]), hits(WL_9834[1])
    if (len(o9), len(n9)) == (0, 1): open(dst, 'wb').write(d); print('already patched'); return 3
    if (len(o9), len(n9)) == (1, 0):
        d[o9[0]:o9[0]+len(WL_9834[0])] = WL_9834[1]
        ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
        open(dst, 'wb').write(d); print('patched at file offset %#x' % o9[0]); return 0
    if o9 or n9: print('unexpected pattern counts'); return 5
    mo, mn, fo, fn = hits(WL_MOV[0]), hits(WL_MOV[1]), hits(WL_FUNC[0]), hits(WL_FUNC[1])
    if (len(mn), len(fn), len(mo), len(fo)) == (1, 1, 0, 0): open(dst, 'wb').write(d); print('already patched'); return 3
    if not mo: print('not needed'); return 4
    if (len(mo), len(fo), len(mn), len(fn)) != (1, 1, 0, 0): print('unexpected pattern counts'); return 5
    d[mo[0]:mo[0]+4] = WL_MOV[1]; d[fo[0]:fo[0]+len(WL_FUNC[0])] = WL_FUNC[1]
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d); print('patched at file offsets %#x and %#x' % (mo[0], fo[0])); return 0

# --- BCD editing
class Hive:
    def __init__(s, path):
        s.path = path; s.d = bytearray(open(path, 'rb').read())
        if s.d[:4] != b'regf': raise ValueError('not a registry hive')
        s.root = struct.unpack_from('<I', s.d, 0x24)[0]
    def cell(s, off): return 0x1000 + off + 4
    def nk(s, off):
        o = s.cell(off); d = s.d
        assert d[o:o+2] == b'nk'
        flags = struct.unpack_from('<H', d, o+2)[0]
        nlen = struct.unpack_from('<H', d, o+0x48)[0]
        name = bytes(d[o+0x4c:o+0x4c+nlen])
        name = name.decode('latin1') if flags & 0x20 else name.decode('utf-16le')
        return dict(off=off, name=name, nsub=struct.unpack_from('<I', d, o+0x14)[0],
                    sublist=struct.unpack_from('<I', d, o+0x1c)[0],
                    nval=struct.unpack_from('<I', d, o+0x24)[0], vlist=struct.unpack_from('<I', d, o+0x28)[0])
    def _list(s, off):
        o = s.cell(off); sig = bytes(s.d[o:o+2]); n = struct.unpack_from('<H', s.d, o+2)[0]
        if sig in (b'lf', b'lh'): return [struct.unpack_from('<I', s.d, o+4+8*i)[0] for i in range(n)]
        if sig == b'li': return [struct.unpack_from('<I', s.d, o+4+4*i)[0] for i in range(n)]
        if sig == b'ri':
            out = []
            for i in range(n): out += s._list(struct.unpack_from('<I', s.d, o+4+4*i)[0])
            return out
        raise ValueError(sig)
    def subkeys(s, k): return [s.nk(x) for x in s._list(k['sublist'])] if k['nsub'] else []
    def find(s, path):
        k = s.nk(s.root)
        for p in path:
            k = next((x for x in s.subkeys(k) if x['name'].lower() == p.lower()), None)
            if k is None: return None
        return k
    def vk_list(s, k):
        if not k['nval']: return []
        lo = s.cell(k['vlist'])
        return [s.cell(struct.unpack_from('<I', s.d, lo+4*i)[0]) for i in range(k['nval'])]
    def cells(s):
        pos = 0x1000; end = 0x1000 + struct.unpack_from('<I', s.d, 0x28)[0]
        while pos < end:
            assert s.d[pos:pos+4] == b'hbin'
            bsz = struct.unpack_from('<I', s.d, pos + 8)[0]; c = pos + 0x20
            while c < pos + bsz:
                sz = struct.unpack_from('<i', s.d, c)[0]; yield c, sz; c += abs(sz)
            pos += bsz
    def alloc(s, n):
        need = (n + 4 + 7) & ~7
        for c, sz in s.cells():
            if sz > 0 and sz >= need:
                if sz - need >= 16:
                    struct.pack_into('<i', s.d, c, -need); struct.pack_into('<i', s.d, c + need, sz - need)
                else: struct.pack_into('<i', s.d, c, -sz)
                a = abs(struct.unpack_from('<i', s.d, c)[0]); s.d[c+4:c+a] = b'\0' * (a - 4)
                return c - 0x1000
        raise MemoryError('BCD store is full (no free cell of %d bytes)' % need)
    def free(s, off):
        c = 0x1000 + off; sz = struct.unpack_from('<i', s.d, c)[0]
        if sz < 0: struct.pack_into('<i', s.d, c, -sz)
    def save(s):
        s1 = struct.unpack_from('<I', s.d, 4)[0] + 1
        struct.pack_into('<II', s.d, 4, s1, s1)
        struct.pack_into('<I', s.d, 0x1fc, 0)
        x = 0
        for i in range(127): x ^= struct.unpack_from('<I', s.d, 4*i)[0]
        struct.pack_into('<I', s.d, 0x1fc, x)
        open(s.path, 'wb').write(s.d)

    def set_bool(s, objguid, elem):
        el = s.find(['Objects', objguid, 'Elements'])
        if el is None: raise KeyError('object %s not found' % objguid)
        subs = s.subkeys(el)
        ex = next((k for k in subs if k['name'].lower() == elem.lower()), None)
        if ex is not None:                       # Already there: set to 1
            for v in s.vk_list(ex):
                nlen, dlen, doff, typ = struct.unpack_from('<HIII', s.d, v + 2)
                if bytes(s.d[v+0x14:v+0x14+nlen]) != b'Element': continue
                if dlen & 0x80000000: s.d[v+8] = 1
                else: s.d[s.cell(doff)] = 1
                return 'set'
            raise ValueError('element %s has no data' % elem)
        sib = s.cell(subs[0]['off'])
        sec = struct.unpack_from('<I', s.d, sib + 0x2c)[0]
        vname = b'Element'
        vk = s.alloc(0x14 + len(vname)); v = s.cell(vk)
        s.d[v:v+2] = b'vk'
        struct.pack_into('<HIIIHH', s.d, v + 2, len(vname), 1 | 0x80000000, 1, 3, 1, 0)
        s.d[v+0x14:v+0x14+len(vname)] = vname
        vl = s.alloc(4); struct.pack_into('<I', s.d, s.cell(vl), vk)
        nm = elem.encode('latin1')
        nk = s.alloc(0x4c + len(nm)); o = s.cell(nk)
        s.d[o:o+0x4c] = s.d[sib:sib+0x4c]
        struct.pack_into('<I', s.d, o + 0x10, el['off'])
        struct.pack_into('<IIIIII', s.d, o + 0x14, 0, 0, 0xffffffff, 0xffffffff, 1, vl)
        struct.pack_into('<I', s.d, o + 0x30, 0xffffffff)
        struct.pack_into('<IIIII', s.d, o + 0x34, 0, 0, len(vname) * 2, 1, 0)
        struct.pack_into('<HH', s.d, o + 0x48, len(nm), 0)
        s.d[o+0x4c:o+0x4c+len(nm)] = nm
        struct.pack_into('<H', s.d, o + 2, struct.unpack_from('<H', s.d, o + 2)[0] | 0x20)
        sk = s.cell(sec); assert s.d[sk:sk+2] == b'sk'
        struct.pack_into('<I', s.d, sk + 0x0c, struct.unpack_from('<I', s.d, sk + 0x0c)[0] + 1)
        entries = sorted([(k['name'], k['off']) for k in subs] + [(elem, nk)], key=lambda x: x[0].upper())
        lo_old = el['sublist']; sig = bytes(s.d[s.cell(lo_old):s.cell(lo_old)+2])
        if sig not in (b'lf', b'lh'): raise ValueError('unsupported subkey list %r' % sig)
        lf = s.alloc(4 + 8 * len(entries)); L = s.cell(lf)
        s.d[L:L+2] = sig; struct.pack_into('<H', s.d, L + 2, len(entries))
        for i, (n, off) in enumerate(entries):
            if sig == b'lf': hint = n.encode('latin1')[:4].ljust(4, b'\0')
            else:
                hv = 0
                for ch in n.upper(): hv = (hv * 37 + ord(ch)) & 0xffffffff
                hint = struct.pack('<I', hv)
            struct.pack_into('<I', s.d, L + 4 + 8*i, off); s.d[L+8+8*i:L+12+8*i] = hint
        po = s.cell(el['off'])
        struct.pack_into('<I', s.d, po + 0x14, len(entries)); struct.pack_into('<I', s.d, po + 0x1c, lf)
        s.free(lo_old)
        return 'added'

GLOBALSETTINGS     = '{7ea2e1ac-2e61-4728-aaa3-896d9d0a9f0e}'

def cmd_bcd(path):
    # Only advancedoptions: Secure Boot refuses to copy security-weakening
    # settings such as nointegritychecks, which makes Setup fail.
    h = Hive(path)
    r = h.set_bool(GLOBALSETTINGS, '16000040')        # advancedoptions Yes
    h.save()
    assert Hive(path).find(['Objects', GLOBALSETTINGS, 'Elements', '16000040']) is not None
    print('advancedoptions %s' % r); return 0

# --- Mark the ISO boot entry as UEFI
def cmd_eltorito(iso, nsect512):
    nsect512 = int(nsect512)
    with open(iso, 'r+b') as f:
        f.seek(17 * 2048); brvd = f.read(2048)
        if not (brvd[0] == 0 and brvd[1:6] == b'CD001' and brvd[7:30].rstrip(b'\0') == b'EL TORITO SPECIFICATION'):
            print('no El Torito boot record'); return 1
        cat_lba = struct.unpack_from('<I', brvd, 0x47)[0]
        f.seek(cat_lba * 2048); cat = bytearray(f.read(64))
        if not (cat[0] == 1 and cat[0x1e:0x20] == b'\x55\xaa' and cat[32] == 0x88): print('unexpected boot catalog'); return 1
        cat[1] = 0xEF; cat[0x1c:0x1e] = b'\0\0'
        s = sum(struct.unpack_from('<16H', cat, 0)) & 0xffff
        struct.pack_into('<H', cat, 0x1c, (-s) & 0xffff)
        struct.pack_into('<H', cat, 32 + 6, min(nsect512, 0xffff))
        f.seek(cat_lba * 2048); f.write(cat)
    print('UEFI boot entry set'); return 0

if __name__ == '__main__':
    cmd, args = sys.argv[1], sys.argv[2:]
    cmds = {'kernel': cmd_kernel, 'bcd': cmd_bcd, 'eltorito': cmd_eltorito,
            'hal': cmd_hal, 'pci': lambda *a: cmd_fix('pci', *a), 'winload': cmd_winload}
    sys.exit(cmds[cmd](*args))
PYEOF
pyh() { python3 -I "$PY" "$@"; }

# --- Inspect the ISO
if [[ $MODE == wim ]]; then
    step "Reading the image"
    INST_KIND=$(printf '%s' "${ISO##*.}" | tr 'A-Z' 'a-z'); INST_SRC=$ISO
    wimlib-imagex info "$INST_SRC" >/dev/null 2>&1 || die "wimlib couldn't read that file. Is it a Windows .wim or .esd image?"
    ok "Found a .$INST_KIND image"
else
step "Reading the ISO"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$ISO" >/dev/null 2>&1 || die "macOS couldn't open that file as a disc image. Is it an .iso?"
S="$MNT/sources"
[[ -f $S/boot.wim ]] || die "This doesn't look like a Windows installation ISO (sources/boot.wim not found)."
INST_KIND=
if   [[ -f $S/install.wim ]]; then INST_KIND=wim
elif [[ -f $S/install.esd ]]; then INST_KIND=esd
elif [[ -f $S/install.swm ]]; then INST_KIND=swm
else die "No sources/install.wim, install.esd or install.swm found on the ISO."; fi
INST_SRC="$S/install.$INST_KIND"
ok "Found boot.wim and install.$INST_KIND"
fi

wim_field() { wimlib-imagex info "$1" "$2" 2>/dev/null | awk -F': *' -v k="$3" '$1==k{print $2; exit}'; }
IMG_COUNT=$(wimlib-imagex info "$INST_SRC" 2>/dev/null | awk -F': *' '$1=="Image Count"{print $2; exit}') || true
[[ $IMG_COUNT =~ ^[0-9]+$ && $IMG_COUNT -ge 1 ]] || die "Couldn't read install.$INST_KIND."

say ""
say "  Editions in this $( [[ $MODE == iso ]] && echo ISO || echo image ):"
LOWEST=999999 HIGHEST=0 ARM_OK=1
for ((i = 1; i <= IMG_COUNT; i++)); do
    info=$(wimlib-imagex info "$INST_SRC" $i 2>/dev/null) || die "Couldn't read edition $i of install.$INST_KIND."
    name=$(awk -F': *' '$1=="Name"{print $2; exit}' <<<"$info")
    arch=$(awk -F': *' '$1=="Architecture"{print $2; exit}' <<<"$info")
    build=$(awk -F': *' '$1=="Build"{print $2; exit}' <<<"$info")
    spb=$(awk -F': *' '$1=="Service Pack Build"{print $2; exit}' <<<"$info")
    printf '    %2d. %-45s %-6s build %s.%s\n' "$i" "$name" "$arch" "$build" "${spb:-0}"
    [[ $arch == ARM64 ]] || ARM_OK=0
    [[ $build =~ ^[0-9]+$ ]] || build=0
    (( build < LOWEST )) && LOWEST=$build
    (( build > HIGHEST )) && HIGHEST=$build
done
(( ARM_OK )) || die "This $MODE contains non-ARM64 editions. This fix applies only to Windows 10 on ARM (ARM64)."
KERNEL_OPTIONAL=0
(( LOWEST == HIGHEST )) && [[ $NO_KERNEL_FIX == *" $LOWEST "* ]] && KERNEL_OPTIONAL=1

# --- Build range check
if (( LOWEST == HIGHEST )) && [[ $EXTRA_BUILDS == *" $LOWEST "* ]]; then
    ok "Build $LOWEST is supported."
    if (( LOWEST == 16176 )); then
        warn "Known issue with build 16176: keyboard and mouse don't work in Setup on QEMU/UTM"
        warn "(this happens without the patch too). Setup has no USB 3 driver; use a USB 2.0 controller."
        ask_yn "Build the patched ISO anyway?" y || die "Cancelled. Nothing was changed."
    fi
    if (( LOWEST == 14324 )); then
        warn "Build 14324: at the text boot menu select 'Disable Driver Signature Enforcement' with the"
        warn "arrow keys and press Enter (7 does nothing; press F8 at Windows Boot Manager if needed)."
        warn "It expires on 15 July 2016: set the VM clock to April 2016. Setup has no working driver"
        warn "for AHCI or NVMe disks: use a VirtIO disk and load the VirtIO viostor driver (w10/ARM64)."
        warn "Use a USB mouse, not a USB tablet (its clicks don't work)."
    fi
    if (( LOWEST == 14901 )); then
        warn "Build 14901: set it up like 14324 (VirtIO disk with viostor, USB mouse, text boot menu with"
        warn "'Disable Driver Signature Enforcement'). In QEMU use -M virt,highmem=off, or USB won't start."
        warn "Set the VM clock to September 2016."
    fi
    if (( LOWEST == 9834 )); then
        warn "Build 9834: only a Windows PE image exists. Like 10586, its HAL supports only GICv2: in QEMU"
        warn "use -M virt,gic-version=2 with -accel hvf,kernel-irqchip=off. Boot it as a RAM disk with"
        warn "'nointegritychecks' set in the BCD, and pick 'Disable Driver Signature Enforcement'"
        warn "at the boot menu. The README has the steps."
    fi
    if (( LOWEST == 10586 )); then
        warn "Build 10586: its HAL supports only GICv2. In QEMU use -M virt,gic-version=2 with"
        warn "-accel hvf,kernel-irqchip=off. Use a VirtIO disk with the viostor driver (w10/ARM64)"
        warn "and a USB mouse, and set the VM clock to early 2016 (it expires on 15 July 2016)."
        warn "32-bit ARM programs are turned off in the image: Apple Silicon can't run them, and"
        warn "on this build trying to stops Windows with a blue screen. See the README for setup."
    fi
elif (( LOWEST < MIN_BUILD || HIGHEST > MAX_BUILD )); then
    say ""
    warn "UNSUPPORTED BUILD: this ISO is build ${LOWEST}$( (( HIGHEST != LOWEST )) && echo "–$HIGHEST")."
    EXTRA_LIST=$(echo $EXTRA_BUILDS | sed 's/ /, /g')
    warn "This patcher supports builds ${MIN_BUILD} to ${MAX_BUILD} and ${EXTRA_LIST} only. Other builds are NOT TESTED:"
    warn "the kernel may not contain the code this patch expects, or may not need patching at all."
    if (( HIGHEST >= 19577 )); then say "   (Build 19577 and later already install fine on Apple Hypervisor Framework without any patch.)"; fi
    ask_yn "Proceed anyway, at your own risk?" n || die "Cancelled. Nothing was changed."
    warn "Proceeding with an unsupported, untested build."
else
    ok "Build ${LOWEST}$( (( HIGHEST != LOWEST )) && echo "–$HIGHEST") is in the supported range (${MIN_BUILD}–${MAX_BUILD})."
fi

# --- Check the kernel early
if [[ $MODE == wim ]]; then
    step "Checking the kernel"
    wimlib-imagex extract "$INST_SRC" 1 /Windows/System32/ntoskrnl.exe --dest-dir="$WORK/k/probe" --no-acls >/dev/null 2>&1 \
        || die "Couldn't read ntoskrnl.exe from the image."
else
    step "Checking the Setup kernel"
    BOOT_COUNT=$(wimlib-imagex info "$S/boot.wim" 2>/dev/null | awk -F': *' '$1=="Image Count"{print $2; exit}')
    wimlib-imagex extract "$S/boot.wim" "$BOOT_COUNT" /Windows/System32/ntoskrnl.exe --dest-dir="$WORK/k/probe" --no-acls >/dev/null 2>&1 \
        || die "Couldn't read ntoskrnl.exe from boot.wim."
fi
rc=0; msg=$(pyh kernel "$WORK/k/probe/ntoskrnl.exe" "$WORK/k/probe/out.exe") || rc=$?
case $rc in
    0) ok "Found the faulting instruction sequence; it can be patched." ;;
    3) ok "This kernel is already patched; the rest will be checked too." ;;
    4) (( KERNEL_OPTIONAL )) && ok "This build's kernel needs no change; other files will be patched." \
        || die "This kernel doesn't contain the instruction that crashes on Apple Silicon, so it doesn't need this patch. Install it as-is." ;;
    *) die "This kernel isn't one this patcher recognises ($msg). It can't be patched automatically." ;;
esac

say ""
say "Ready to build the patched $( [[ $MODE == iso ]] && echo ISO || echo image ). This takes roughly 10–30 minutes and needs about $(human $NEED) of temporary space."
ask_yn "Start now?" y || die "Cancelled. Nothing was changed."

# --- Copy the ISO contents
if [[ $MODE == iso ]]; then
step "Copying ISO contents"
rsync -a --exclude '/sources/install.wim' --exclude '/sources/install.esd' --exclude '/sources/install*.swm' \
      --exclude '/sources/boot.wim' "$MNT/" "$WORK/media/" || die "Copying the ISO contents failed."
chmod -R u+w "$WORK/media"
ok "Done"
fi

patch_cached() { # patch_cached kernel|hal|pci|winload FILE: print the path of a patched copy (cached), "" if not needed
    local kind=$1 src=$2 sha out rc
    sha=$(shasum -a 256 "$src" | cut -c1-64); out="$WORK/k/$kind-$sha"
    if [[ -f $out.none ]]; then echo ""; return 0; fi
    if [[ ! -f $out ]]; then
        rc=0; msg=$(pyh "$kind" "$src" "$out" 2>&1) || rc=$?
        if [[ ($kind != kernel || $KERNEL_OPTIONAL == 1) && $rc == 4 ]]; then : > "$out.none"; echo ""; return 0; fi
        if [[ $rc != 0 && $rc != 3 ]]; then rm -f "$out"; echo "ERR:$msg"; return 1; fi
    fi
    echo "$out"
}

# Patch every image in a .wim (with_template=1 also does BCD-Template and WinRE)
patch_wim() {
    local wim=$1 label=$2 tpl=${3:-0} n i tmp pnt cmds sha re kfix f d build
    n=$(wimlib-imagex info "$wim" | awk -F': *' '$1=="Image Count"{print $2; exit}')
    for ((i = 1; i <= n; i++)); do
        tmp="$WORK/k/x-${label//[^A-Za-z0-9]/}-$i"; rm -rf "$tmp"; mkdir -p "$tmp"; cmds="$tmp/cmds"; : > "$cmds"; kfix=0
        if wimlib-imagex extract "$wim" $i /Windows/System32/ntoskrnl.exe --dest-dir="$tmp" --no-acls >/dev/null 2>&1; then
            pnt=$(patch_cached kernel "$tmp/ntoskrnl.exe") || die "$label image $i: kernel can't be patched (${pnt#ERR:})."
            [[ -n $pnt ]] && { printf 'add "%s" /Windows/System32/ntoskrnl.exe\n' "$pnt" >> "$cmds"; kfix=1; }
        else
            warn "$label image $i has no ntoskrnl.exe; skipping its kernel."
        fi
        # Older builds also need hal.dll, pci.sys and winload.efi fixes (files that don't need them are left alone)
        d=0
        for f in hal:/Windows/System32/hal.dll pci:/Windows/System32/drivers/pci.sys \
                 winload:/Windows/System32/winload.efi winload:/Windows/System32/Boot/winload.efi; do
            d=$((d + 1)); mkdir -p "$tmp/$d"
            wimlib-imagex extract "$wim" $i "${f#*:}" --dest-dir="$tmp/$d" --no-acls >/dev/null 2>&1 || continue
            pnt=$(patch_cached "${f%%:*}" "$tmp/$d/$(basename "${f#*:}")") || die "$label image $i: ${f#*:} can't be patched (${pnt#ERR:})."
            [[ -n $pnt ]] && printf 'add "%s" %s\n' "$pnt" "${f#*:}" >> "$cmds"
        done
        # Build 10586 stops with a blue screen (PANIC_STACK_SWITCH) when a 32-bit ARM program
        # starts, as Apple Silicon can't run 32-bit ARM code. Without wowarmhw.dll such programs
        # fail to start instead.
        build=$(wimlib-imagex info "$wim" $i | awk -F': *' '$1=="Build"{print $2; exit}')
        if [[ $NO_KERNEL_FIX == *" $build "* ]] && wimlib-imagex dir "$wim" $i --path=/Windows/System32/wowarmhw.dll >/dev/null 2>&1; then
            printf 'rename /Windows/System32/wowarmhw.dll /Windows/System32/wowarmhw.dll.disabled\n' >> "$cmds"
        fi
        if (( tpl )); then
            if wimlib-imagex extract "$wim" $i /Windows/System32/config/BCD-Template --dest-dir="$tmp" --no-acls >/dev/null 2>&1; then
                chmod u+w "$tmp/BCD-Template"; pyh bcd "$tmp/BCD-Template" >/dev/null || die "Couldn't edit BCD-Template in image $i."
                printf 'add "%s" /Windows/System32/config/BCD-Template\n' "$tmp/BCD-Template" >> "$cmds"
            else
                warn "$label image $i has no BCD-Template; the installed system won't get the boot settings automatically."
            fi
            # Recovery image (named Winre.wim or winre.wim; build 10586 keeps it in \Recovery\WindowsRE)
            re=$( { wimlib-imagex dir "$wim" $i --path=/Windows/System32/Recovery 2>/dev/null
                    wimlib-imagex dir "$wim" $i --path=/Recovery/WindowsRE 2>/dev/null; } \
                  | grep -i -e '^/Windows/System32/Recovery/winre\.wim$' -e '^/Recovery/WindowsRE/winre\.wim$' | head -1) || true
            if [[ -n $re ]] && wimlib-imagex extract "$wim" $i "$re" --dest-dir="$tmp/re" --no-acls >/dev/null 2>&1; then
                sha=$(shasum -a 256 "$tmp/re/$(basename "$re")" | cut -c1-64)
                if [[ ! -f $WORK/k/winre-$sha.wim ]]; then
                    mv "$tmp/re/$(basename "$re")" "$WORK/k/winre-$sha.wim"; chmod u+w "$WORK/k/winre-$sha.wim"
                    patch_wim "$WORK/k/winre-$sha.wim" "  WinRE (recovery)" 0
                    wimlib-imagex optimize "$WORK/k/winre-$sha.wim" >/dev/null 2>&1 || die "Rebuilding WinRE failed."
                fi
                printf 'add "%s" "%s"\n' "$WORK/k/winre-$sha.wim" "$re" >> "$cmds"
            else
                warn "$label image $i has no recovery image (winre.wim); skipping it."
            fi
        fi
        if [[ -s $cmds ]]; then
            wimlib-imagex update "$wim" $i < "$cmds" >/dev/null 2>&1 || die "Updating $label image $i failed."
            # Check it worked
            rm -rf "$tmp/v"; mkdir -p "$tmp/v"
            if (( kfix )); then
                wimlib-imagex extract "$wim" $i /Windows/System32/ntoskrnl.exe --dest-dir="$tmp/v" --no-acls >/dev/null 2>&1 \
                    && { rc=0; pyh kernel "$tmp/v/ntoskrnl.exe" "$tmp/v/chk" >/dev/null || rc=$?; [[ $rc == 3 ]] || die "Verification failed for $label image $i."; }
            fi
            if grep -q ' /Windows/System32/winload.efi$' "$cmds"; then
                wimlib-imagex extract "$wim" $i /Windows/System32/winload.efi --dest-dir="$tmp/v" --no-acls >/dev/null 2>&1 \
                    && { rc=0; pyh winload "$tmp/v/winload.efi" "$tmp/v/chk" >/dev/null || rc=$?; [[ $rc == 3 ]] || die "Verification failed for $label image $i (winload.efi)."; }
            fi
        fi
        ok "$label image $i of $n: $(wimlib-imagex info "$wim" $i | awk -F': *' '$1=="Name"{print $2; exit}')"
        rm -rf "$tmp"
    done
}

# --- A bare install image: patch it and stop (no boot.wim, no ISO)
if [[ $MODE == wim ]]; then
    step "Preparing the image"
    case $INST_KIND in
        wim) cp "$INST_SRC" "$WORK/install.wim" ;;
        esd) say "    Converting install.esd to install.wim (this is the slow part)…"
             wimlib-imagex export "$INST_SRC" all "$WORK/install.wim" --compress=LZX >/dev/null || die "Converting install.esd failed." ;;
    esac
    chmod u+w "$WORK/install.wim"
    ok "Ready"
    # A Windows PE image (build 9834) has no WinRE and boots from a RAM disk: system files only
    PE=0; [[ $(wim_field "$WORK/install.wim" 1 "Installation Type") == WindowsPE ]] && PE=1
    if (( PE )); then
        step "Patching the Windows PE image (system files)"
        patch_wim "$WORK/install.wim" "Windows PE" 0
    else
        step "Patching the image (system files, WinRE and boot settings)"
        patch_wim "$WORK/install.wim" "install" 1
    fi
    say "    Rebuilding the image…"
    wimlib-imagex optimize "$WORK/install.wim" >/dev/null 2>&1 || die "Rebuilding the image failed."
    rm -f "$OUT"; mv "$WORK/install.wim" "$OUT"
    ok "$(basename "$OUT") ($(human "$(stat -f %z "$OUT")"))"
    say ""
    say "${G}${B}Done!${N}  Patched image:"
    say "  $OUT"
    say ""
    if (( PE )); then
        say "${B}How to boot it:${N} use it as sources\\boot.wim on a FAT32 disk with Boot Manager, boot.sdi"
        say "and a BCD that has ${B}nointegritychecks${N} turned on. The README's section on build 9834"
        say "has the steps and the QEMU settings."
        exit 0
    fi
    say "${B}How to install:${N} apply it to a disk from Windows PE with DISM, then run bcdboot."
    say "The README's section on build 10586 has the steps and the QEMU settings."
    say "After bcdboot, run ${B}bcdedit /store S:\\EFI\\Microsoft\\Boot\\BCD /set {default} nointegritychecks on${N}"
    say "(S: is the EFI partition), or Boot Manager will refuse the patched winload.efi."
    exit 0
fi

# --- boot.wim
step "Patching boot.wim (Windows Setup environment)"
cp "$S/boot.wim" "$WORK/boot.wim"; chmod u+w "$WORK/boot.wim"
patch_wim "$WORK/boot.wim" "boot.wim" 0
wimlib-imagex optimize "$WORK/boot.wim" >/dev/null 2>&1 || die "Rebuilding boot.wim failed."
mv "$WORK/boot.wim" "$WORK/media/sources/boot.wim"
ok "boot.wim done"

# --- Install image
step "Preparing install.$INST_KIND"
case $INST_KIND in
    wim) cp "$INST_SRC" "$WORK/install.wim" ;;
    esd) say "    Converting install.esd to install.wim (this is the slow part)…"
         wimlib-imagex export "$INST_SRC" all "$WORK/install.wim" --compress=LZX >/dev/null || die "Converting install.esd failed." ;;
    swm) wimlib-imagex join "$WORK/install.wim" "$S"/install*.swm >/dev/null || die "Joining install.swm parts failed." ;;
esac
chmod u+w "$WORK/install.wim"
ok "Ready"

step "Patching install image (kernel, WinRE and boot settings for the installed system)"
patch_wim "$WORK/install.wim" "install" 1
say "    Rebuilding install.wim…"
wimlib-imagex optimize "$WORK/install.wim" >/dev/null 2>&1 || die "Rebuilding install.wim failed."
INST_SZ=$(stat -f %z "$WORK/install.wim")
if (( INST_SZ > 4000000000 )); then
    say "    Splitting install.wim into install.swm parts (ISO9660 4 GB file limit)…"
    wimlib-imagex split "$WORK/install.wim" "$WORK/media/sources/install.swm" 3800 >/dev/null || die "Splitting install.wim failed."
    rm -f "$WORK/install.wim"
else
    mv "$WORK/install.wim" "$WORK/media/sources/install.wim"
fi
ok "Install image done"

# --- ISO boot settings
step "Adding boot settings to the ISO's boot configuration"
found=0
for b in "$WORK/media/efi/microsoft/boot/bcd" "$WORK/media/boot/bcd"; do
    [[ -f $b ]] || continue
    chmod u+w "$b"; pyh bcd "$b" >/dev/null || die "Couldn't edit $b"
    ok "${b#$WORK/media/}: advancedoptions Yes"; found=1
done
(( found )) || die "No BCD file found on the ISO (efi/microsoft/boot/bcd)."

# --- Build ISO
step "Building the patched ISO"
EFIIMG=efi/microsoft/boot/efisys.bin
[[ -f $WORK/media/$EFIIMG ]] || EFIIMG=efi/microsoft/boot/efisys_noprompt.bin
[[ -f $WORK/media/$EFIIMG ]] || die "UEFI boot image (efi/microsoft/boot/efisys.bin) not found on the ISO."
LABEL=$(diskutil info "$MNT" 2>/dev/null | awk -F': *' '/Volume Name/{print $2; exit}')
LABEL=$(printf '%s' "${LABEL:-WIN10_ARM64}" | tr -cd 'A-Za-z0-9_' | cut -c1-32); LABEL=${LABEL:-WIN10_ARM64}
hdiutil detach -quiet "$MNT" 2>/dev/null || hdiutil detach -force -quiet "$MNT" || true; MNT=
rm -f "$OUT"
hdiutil makehybrid -quiet -o "$OUT" "$WORK/media" -iso -joliet -udf -udf-version 1.50 \
    -eltorito-boot "$WORK/media/$EFIIMG" -no-emul-boot -default-volume-name "$LABEL" || die "hdiutil makehybrid failed."
pyh eltorito "$OUT" $(( $(stat -f %z "$WORK/media/$EFIIMG") / 512 )) >/dev/null || die "Couldn't make the ISO UEFI-bootable."
ok "$(basename "$OUT") ($(human "$(stat -f %z "$OUT")"))"

# --- Check the new ISO
step "Checking the new ISO"
MNT="$WORK/chk"; mkdir -p "$MNT"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$OUT" >/dev/null 2>&1 || die "The new ISO can't be opened."
[[ -f $MNT/sources/boot.wim && -f $MNT/efi/microsoft/boot/bcd ]] || die "The new ISO is missing files."
[[ -f $MNT/sources/install.wim || -f $MNT/sources/install.swm ]] || die "The new ISO has no install image."
rm -rf "$WORK/k/final"; mkdir -p "$WORK/k/final"
wimlib-imagex extract "$MNT/sources/boot.wim" "$BOOT_COUNT" /Windows/System32/ntoskrnl.exe --dest-dir="$WORK/k/final" --no-acls >/dev/null 2>&1
rc=0; pyh kernel "$WORK/k/final/ntoskrnl.exe" "$WORK/k/final/c" >/dev/null || rc=$?
[[ $rc == 3 || ($rc == 4 && $KERNEL_OPTIONAL == 1) ]] || die "The Setup kernel in the new ISO isn't patched."
hdiutil detach -quiet "$MNT" 2>/dev/null || true; MNT=
ok "Files and patched kernel present"

# --- Done
say ""
say "${G}${B}Done!${N}  Patched ISO:"
say "  $OUT"
say ""
say "${B}How to install:${N}"
say "  1. Attach the patched ISO to a new ARM64 Windows VM (e.g. UTM → Virtualize → Windows)."
say "  2. When asked, press any key to boot from the CD."
say "  3. A ${B}Startup Settings${N} menu appears on its own. Press ${B}7${N}"
say "     (\"Disable driver signature enforcement\")."
say "  4. Install Windows as usual. After each restart, the same menu appears; press ${B}7${N} again."
say ""
say "${B}Why the menu:${N} the fixed kernel no longer carries Microsoft's signature, so Windows only"
say "loads it with signature enforcement disabled. Option 7 does that for one boot, so you'll"
say "press 7 at every startup. Choosing anything else (or Enter) gives a blank blue screen;"
say "just restart the VM and press 7."
say ""
say "${Y}Note:${N} a Windows update that replaces ntoskrnl.exe will bring the crash back."
