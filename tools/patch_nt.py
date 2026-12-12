"""Win10ARMonHVF: patch ntoskrnl.exe from Windows 10 ARM64 builds 19041-19045.
Replaces an instruction Apple Silicon won't run with an equivalent one.
Old: add x8,x10,#8 ; str x9,[x9,#16]! ; str x8,[x10],#16
New: add x8,x9,#16 ; stp x8,x9,[x9,#8]  ; mov x9,x8
Usage: patch_nt.py input.exe output.exe
"""
import struct, sys
OLD = struct.pack('<6I', 0x9100212a, 0xf9000120, 0x528007eb, 0x91002148, 0xf8010d29, 0xf8010548)
NEW = struct.pack('<6I', 0x9100212a, 0xf9000120, 0x528007eb, 0x91004128, 0xa900a528, 0xaa0803e9)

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

def main(src, dst):
    d = bytearray(open(src, 'rb').read())
    n = d.count(OLD)
    if n != 1:
        if d.count(NEW) == 1: print('already patched'); open(dst, 'wb').write(d); return
        sys.exit('expected exactly one match, found %d' % n)
    i = d.find(OLD); d[i:i+len(OLD)] = NEW
    old_ck = struct.unpack_from('<I', d, pe_checksum(d)[1])[0]
    ck, co = pe_checksum(d); struct.pack_into('<I', d, co, ck)
    open(dst, 'wb').write(d)
    print('patched at file offset %#x; checksum %#x -> %#x' % (i + 16, old_ck, ck))
if __name__ == '__main__': main(sys.argv[1], sys.argv[2])
