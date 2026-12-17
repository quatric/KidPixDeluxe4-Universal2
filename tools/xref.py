#!/usr/bin/env python3
"""Cross-reference of the lifted program: which functions call an import or a function.

usage: tools/xref.py <lift dir> import <name>...   functions calling those imports (directly or through glue)
       tools/xref.py <lift dir> callers <addr|name>   functions calling that function
       tools/xref.py <lift dir> callees <addr|name>   functions and imports that function calls
       tools/xref.py <lift dir> imports              every import with its callers (one line each)
"""

import glob
import os
import re
import struct
import sys

IMPORT_TV = 0x00F00000
DATA_BASE = 0x02000000
TOC = 0x02008000


def load(d):
    data = open(os.path.join(d, "data.bin"), "rb").read()
    names = re.findall(r'^\t"([^"]*)",$', open(os.path.join(d, "image.c")).read(), re.M)
    funcs = {}  # addr -> [name, body]
    for f in sorted(glob.glob(os.path.join(d, "f*.c"))):
        cur = None
        last = ""
        for line in open(f):
            if line.startswith("// "):
                last = line[3:].rstrip("\n")
                continue
            m = re.match(r"(?:static )?void ([FB])_([0-9a-f]{8})\(PPC \*c\)$", line)
            if m:
                a = int(m.group(2), 16)
                if a not in funcs:
                    funcs[a] = [last if m.group(1) == "F" else "", ""]
                elif m.group(1) == "F":
                    funcs[a][0] = last
                cur = funcs[a]
                continue
            if cur is not None:
                cur[1] += line
                if line.startswith("}"):
                    cur = None
    glue = {}
    for a, (nm, body) in funcs.items():
        m = re.search(r"R\(2\) \+ \(uint32_t\)(-?\d+); R\(12\) = LD32\(ea\); \}.*ppc_call", body, re.S)
        if m and body.count("\n") < 12:
            o = TOC + int(m.group(1)) - DATA_BASE
            tv = struct.unpack(">I", data[o : o + 4])[0]
            i = (tv - IMPORT_TV) // 8
            if 0 <= i < len(names):
                glue[a] = names[i]
    calls = {a: set(int(x, 16) for x in re.findall(r"\bF_([0-9a-f]{8})\(c\)", body)) for a, (nm, body) in funcs.items()}
    return funcs, glue, calls


def label(funcs, a):
    nm = funcs.get(a, ["?"])[0]
    return "%08x %s" % (a, nm)


def main():
    d, cmd = sys.argv[1], sys.argv[2]
    funcs, glue, calls = load(d)

    def addr(s):
        try:
            return int(s, 16)
        except ValueError:
            return next(a for a, (nm, _) in funcs.items() if nm == s or nm.startswith(s + "__") or nm.startswith(s))

    if cmd == "import":
        want = set(sys.argv[3:])
        g = {a for a, n in glue.items() if n in want}
        for a in sorted(calls):
            hit = sorted(glue[x] for x in calls[a] & g)
            if hit and a not in glue:
                print("%s: %s" % (label(funcs, a), " ".join(sorted(set(hit)))))
    elif cmd == "imports":
        by = {}
        for a in calls:
            if a in glue:
                continue
            for x in calls[a]:
                if x in glue:
                    by.setdefault(glue[x], set()).add(funcs[a][0] or "%08x" % a)
        for n in sorted(by):
            print("%s: %s" % (n, ", ".join(sorted(by[n]))))
    elif cmd == "callers":
        t = addr(sys.argv[3])
        for a in sorted(calls):
            if t in calls[a]:
                print(label(funcs, a))
    elif cmd == "callees":
        t = addr(sys.argv[3])
        for x in sorted(calls.get(t, ())):
            print(glue.get(x) and "import " + glue[x] or label(funcs, x))


main()
