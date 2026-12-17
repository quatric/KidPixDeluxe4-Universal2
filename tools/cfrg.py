#!/usr/bin/env python3
# Extracts one code fragment of a CFM file by the name its 'cfrg' 0 resource
# gives it (a data fork may hold several PEF containers).
# usage: tools/cfrg.py <file> <fragment name> <output>
import struct
import sys


def cfrg(path):
    d = open(path + "/..namedfork/rsrc", "rb").read()
    do, mo, _, ml = struct.unpack(">IIII", d[:16])
    m = d[mo : mo + ml]
    tl = struct.unpack(">H", m[24:26])[0]
    n = struct.unpack(">H", m[tl : tl + 2])[0] + 1
    for i in range(n):
        t, cnt, off = struct.unpack(">4sHH", m[tl + 2 + 8 * i : tl + 10 + 8 * i])
        if t != b"cfrg":
            continue
        o = struct.unpack(">I", m[tl + off + 4 : tl + off + 8])[0] & 0xFFFFFF
        ln = struct.unpack(">I", d[do + o : do + o + 4])[0]
        c = d[do + o + 4 : do + o + 4 + ln]
        frags = []
        p = 32
        for _ in range(struct.unpack(">I", c[28:32])[0]):
            where, off, length = (
                c[p + 23],
                struct.unpack(">I", c[p + 24 : p + 28])[0],
                struct.unpack(">I", c[p + 28 : p + 32])[0],
            )
            size = struct.unpack(">H", c[p + 40 : p + 42])[0]
            name = c[p + 43 : p + 43 + c[p + 42]].decode("mac_roman")
            frags.append((name, where, off, length))
            p += size
        return frags
    return []


def main():
    path, want, out = sys.argv[1:4]
    data = open(path, "rb").read()
    for name, where, off, length in cfrg(path):
        if name == want and where == 1:  # kDataForkCFragLocator
            if not length:
                length = len(data) - off
            blob = data[off : off + length]
            if blob[:12] != b"Joy!peffpwpc":
                sys.exit("%s: no PEF container at %#x" % (want, off))
            open(out, "wb").write(blob)
            return
    sys.exit("no data-fork fragment %r in %s" % (want, path))


main()
