"""Locate every Method(_DSM) in a set of AML tables, report its enclosing
Scope/Device path, the first opcode(s) of its body, and any UUIDs it compares
against. Minimal byte-level parser (no iasl needed).

usage: python3 -I aml_dsm.py DIR [DIR2]   (DIR2: compare bodies by scope path)
"""
import os, sys, re, struct, uuid, hashlib

def pkglen(b, i):
    lead = b[i]
    n = lead >> 6
    if n == 0:
        return lead & 0x3F, 1
    v = lead & 0x0F
    for k in range(n):
        v |= b[i + 1 + k] << (4 + 8 * k)
    return v, n + 1

SEG = re.compile(rb"[A-Z_][A-Z0-9_]{3}")

def namestring(b, i):
    s, j = "", i
    if b[j] == 0x5C:
        s, j = "\\", j + 1
    while b[j] == 0x5E:
        s, j = s + "^", j + 1
    if b[j] == 0x2E:
        segs, j = 2, j + 1
    elif b[j] == 0x2F:
        segs, j = b[j + 1], j + 2
    elif b[j] == 0x00:
        return s, j + 1
    else:
        segs = 1
    parts = []
    for _ in range(segs):
        seg = b[j:j + 4]
        if not SEG.fullmatch(seg):
            return None, None
        parts.append(seg.decode().rstrip("_") or "_")
        j += 4
    return s + ".".join(parts), j

def scan(path):
    b = open(path, "rb").read()
    end = struct.unpack_from("<I", b, 4)[0]
    scopes, dsms = [], []
    for i in range(36, min(end, len(b)) - 6):
        op = b[i]
        try:
            if op == 0x10 or (op == 0x5B and b[i + 1] == 0x82):
                k = i + (2 if op == 0x5B else 1)
                ln, nb = pkglen(b, k)
                nm, after = namestring(b, k + nb)
                if nm and k + ln <= end:
                    scopes.append((i, k + ln, nm, "Device" if op == 0x5B else "Scope"))
            elif op == 0x14:
                ln, nb = pkglen(b, i + 1)
                nm, after = namestring(b, i + 1 + nb)
                if nm and nm.endswith("_DSM") and i + 1 + ln <= end:
                    flags = b[after]
                    dsms.append((i, i + 1 + ln, after + 1, flags))
        except IndexError:
            pass
    out = []
    for (s, e, body, flags) in dsms:
        encl = sorted([sc for sc in scopes if sc[0] < s and sc[1] >= e], key=lambda x: x[0])
        path_ = ""
        for sc in encl:
            nm = sc[2]
            path_ = nm if nm.startswith("\\") else (path_ + "." + nm if path_ else nm)
        raw = b[body:e]
        uuids = []
        for m in re.finditer(rb"\x11[\x00-\x3f]\x0a\x10", raw):  # Buffer(16)
            u = raw[m.end():m.end() + 16]
            if len(u) == 16:
                uuids.append(str(uuid.UUID(bytes_le=bytes(u))))
        out.append(dict(path=path_ or "?", off=s, args=flags & 7, serialized=bool(flags & 8),
                        first=raw[:24].hex(" "), uuids=uuids, sha=hashlib.sha1(raw).hexdigest()[:10],
                        size=len(raw)))
    return out

FIRST = {0xA0: "If", 0x70: "Store", 0xA4: "Return", 0x08: "Name", 0x8A: "CreateDWordField",
         0x5B: "ExtOp", 0x14: "Method"}

def report(d):
    res = {}
    for f in sorted(os.listdir(d)):
        if f.endswith(".aml") and open(os.path.join(d, f), "rb").read(4) in (b"SSDT", b"DSDT"):
            for m in scan(os.path.join(d, f)):
                m["file"] = f
                res.setdefault(m["path"], []).append(m)
    return res

A = report(sys.argv[1])
for p in sorted(A):
    for m in A[p]:
        first = FIRST.get(int(m["first"][:2], 16), "?")
        print(f"{m['file']:11s} {p:34s} size={m['size']:4d} sha={m['sha']} first-op={first:6s} "
              f"bytes=[{m['first']}]")
        for u in m["uuids"]:
            print(f"{'':12s}  compares UUID {u}")
if len(sys.argv) > 2:
    B = report(sys.argv[2])
    print("\n--- _DSM bodies that differ between the two dirs (by scope path):")
    for p in sorted(set(A) | set(B)):
        a = sorted(x["sha"] for x in A.get(p, []))
        b = sorted(x["sha"] for x in B.get(p, []))
        if a != b:
            print(f"  {p:34s} dir1={[(x['file'], x['sha']) for x in A.get(p, [])]} "
                  f"dir2={[(x['file'], x['sha']) for x in B.get(p, [])]}")
