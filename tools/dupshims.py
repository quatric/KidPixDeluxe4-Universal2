#!/usr/bin/env python3
# Lists shim names registered by more than one runtime file (the first one
# registered wins, which depends on link order).
import os, re, sys, collections

rt = sys.argv[1] if len(sys.argv) > 1 else "xlate/rt"
where = collections.defaultdict(list)
for f in sorted(os.listdir(rt)):
    if f.endswith((".m", ".c")):
        src = open(os.path.join(rt, f), errors="replace").read()
        for t in re.findall(r"static const ShimDef \w+\[\] = \{(.*?)\};", src, re.S):
            for n in re.findall(r'\bS\(([A-Za-z0-9_]+)\)|\{"([A-Za-z0-9_]+)",', t):
                where[n[0] or n[1]].append(f)
bad = {n: fs for n, fs in where.items() if len(fs) > 1}
for n in sorted(bad):
    print(n, " ".join(bad[n]))
sys.exit(1 if bad else 0)
