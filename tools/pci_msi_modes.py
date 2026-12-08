import plistlib, struct, sys
roots = plistlib.load(open(sys.argv[1], "rb"))
def walk(o):
    if isinstance(o, dict):
        yield o
        for c in o.get("IORegistryEntryChildren", []) or []: yield from walk(c)
    elif isinstance(o, list):
        for x in o: yield from walk(x)
u32 = lambda b, o=0: struct.unpack_from("<I", b, o)[0]
seen = set()
for d in walk(roots):
    if d.get("IOObjectClass") != "IOPCIDevice" or d.get("IORegistryEntryID") in seen: continue
    seen.add(d.get("IORegistryEntryID"))
    caps = d.get("Capability Offsets", {}) or {}
    ven = u32(d["vendor-id"]) & 0xFFFF if "vendor-id" in d else 0
    dev = u32(d["device-id"]) & 0xFFFF if "device-id" in d else 0
    cls = u32(d["class-code"]) if "class-code" in d else 0
    specs = d.get("IOInterruptSpecifiers", []) or []
    types = [u32(s, 4) for s in specs if len(s) >= 8]
    nmsi = sum(1 for t in types if t & 0x30000)
    mc = d.get("IOPCIMSIMessageControl")
    msi = caps.get("MSICapability"); msix = caps.get("MSIXCapability")
    print(f"{str(d.get('IORegistryEntryName')):10s} {ven:04x}:{dev:04x} cls={cls:06x} "
          f"MSI@{hex(msi) if msi else '-':5s} MSIX@{hex(msix) if msix else '-':5s} "
          f"MsgCtl={hex(mc) if mc is not None else '-':7s} MSIMode={str(d.get('IOPCIMSIMode','-')):5s} "
          f"specs={len(specs)} msi_specs={nmsi} types={[hex(t) for t in types]}")
