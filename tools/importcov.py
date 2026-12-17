#!/usr/bin/env python3
# Splits a PEF's imports into those the runtime has a shim for and those it lacks.
# usage: tools/importcov.py <PEF> <rt dir> <out dir>
import os, re, sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "xlate"))
from pef import PEF

pef, rt, out = sys.argv[1:4]
have = set()
for f in os.listdir(rt):
    if f.endswith((".m", ".c")):
        have |= set(re.findall(r"\bS\(([A-Za-z0-9_]+)\)", open(os.path.join(rt, f), errors="replace").read()))
        have |= set(re.findall(r'\{"([A-Za-z0-9_]+)",\s*sh_', open(os.path.join(rt, f), errors="replace").read()))
p = PEF(pef)
lib_of = {}
for nm, cl, *rest in p.imports:
    lib_of[nm] = rest
names = [i[0] for i in p.imports]
need = sorted(set(names))
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "imports.txt"), "w").write("\n".join(need) + "\n")
open(os.path.join(out, "have.txt"), "w").write("\n".join(n for n in need if n in have) + "\n")
miss = [n for n in need if n not in have]
open(os.path.join(out, "missing.txt"), "w").write("\n".join(miss) + "\n")
print("%d imports, %d shimmed, %d missing" % (len(need), len(need) - len(miss), len(miss)))
