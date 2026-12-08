"""Sample IOKit interrupt-accounting counters (no kext, no root) and print
first-level interrupt rates per device/interrupt index.

usage: python3 -I irqrate.py SECONDS [FILTER]
  FILTER: only show subgroups starting with this (default: XHC); "all" = every
          device whose count changed.
"""
import ctypes as C, sys, time

cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
ior = C.CDLL("/usr/lib/libIOReport.dylib")
V = C.c_void_p
cf.CFStringCreateWithCString.restype = V
cf.CFStringCreateWithCString.argtypes = [V, C.c_char_p, C.c_uint32]
cf.CFStringGetCString.restype = C.c_bool
cf.CFStringGetCString.argtypes = [V, C.c_char_p, C.c_long, C.c_uint32]
cf.CFDictionaryCreateMutableCopy.restype = V
cf.CFDictionaryCreateMutableCopy.argtypes = [V, C.c_long, V]
cf.CFDictionaryGetValue.restype = V
cf.CFDictionaryGetValue.argtypes = [V, V]
cf.CFArrayGetCount.restype = C.c_long
cf.CFArrayGetCount.argtypes = [V]
cf.CFArrayGetValueAtIndex.restype = V
cf.CFArrayGetValueAtIndex.argtypes = [V, C.c_long]
cf.CFRelease.argtypes = [V]
ior.IOReportCopyChannelsInGroup.restype = V
ior.IOReportCopyChannelsInGroup.argtypes = [V, V, C.c_uint64, C.c_uint64, C.c_uint64]
ior.IOReportCreateSubscription.restype = V
ior.IOReportCreateSubscription.argtypes = [V, V, C.POINTER(V), C.c_uint64, V]
ior.IOReportCreateSamples.restype = V
ior.IOReportCreateSamples.argtypes = [V, V, V]
for fn in ("IOReportChannelGetSubGroup", "IOReportChannelGetChannelName"):
    getattr(ior, fn).restype = V
    getattr(ior, fn).argtypes = [V]
ior.IOReportSimpleGetIntegerValue.restype = C.c_int64
ior.IOReportSimpleGetIntegerValue.argtypes = [V, C.c_int32]
UTF8 = 0x08000100

def cfs(s): return cf.CFStringCreateWithCString(None, s.encode(), UTF8)
def pys(r):
    if not r: return ""
    b = C.create_string_buffer(512)
    return b.value.decode() if cf.CFStringGetCString(r, b, 512, UTF8) else ""

secs = float(sys.argv[1]) if len(sys.argv) > 1 else 10
flt = sys.argv[2] if len(sys.argv) > 2 else "XHC"

chans = ior.IOReportCopyChannelsInGroup(cfs("Interrupt Statistics (by index)"), None, 0, 0, 0)
if not chans: sys.exit("no interrupt-accounting channels found")
mchans = cf.CFDictionaryCreateMutableCopy(None, 0, chans)
subbed = V()
sub = ior.IOReportCreateSubscription(None, mchans, C.byref(subbed), 0, None)
if not sub: sys.exit("IOReportCreateSubscription failed")
KEY = cfs("IOReportChannels")

def sample():
    s = ior.IOReportCreateSamples(sub, subbed, None)
    arr = cf.CFDictionaryGetValue(s, KEY)
    out = {}
    for i in range(cf.CFArrayGetCount(arr)):
        ch = cf.CFArrayGetValueAtIndex(arr, i)
        if pys(ior.IOReportChannelGetChannelName(ch)).strip() != "First Level Interrupt Handler Count":
            continue
        out[pys(ior.IOReportChannelGetSubGroup(ch))] = ior.IOReportSimpleGetIntegerValue(ch, 0)
    cf.CFRelease(s)
    return out

print(f"sampling {secs:.0f} s (for the typing test: type continuously until it finishes)...",
      file=sys.stderr, flush=True)
import os, re, subprocess
TRACK = os.environ.get("TRACK_HID") == "1"
def hid_idle():
    o = subprocess.run(["ioreg", "-c", "IOHIDSystem", "-r", "-d", "1"],
                       capture_output=True, text=True).stdout
    m = re.search(r'"HIDIdleTime" = (\d+)', o)
    return int(m.group(1)) / 1e9 if m else None
hid = []
if TRACK:
    print("\n>>>>>>>>>>  GO - TYPE NOW, keep pressing keys  <<<<<<<<<<\n", file=sys.stderr, flush=True)
t0, a = time.monotonic(), sample()
prev, tprev = a, t0
per_sec = {}
while time.monotonic() - t0 < secs:
    time.sleep(1.0)
    cur, t = sample(), time.monotonic()
    for k, v in cur.items():
        per_sec.setdefault(k, []).append(v - prev.get(k, v))
    if TRACK:
        idle = hid_idle()
        hid.append(1 if idle is not None and idle < (t - tprev) else 0)
    prev, tprev = cur, t
b, el = prev, tprev - t0
if TRACK:
    print("\n>>>>>>>>>>  STOP  <<<<<<<<<<\n", file=sys.stderr, flush=True)

print(f"window {el:.1f} s; first-level interrupts (count, rate/s, per-second deltas)")
for k in sorted(b):
    d = b[k] - a.get(k, b[k])
    if (flt == "all" and d) or (flt != "all" and k.startswith(flt)):
        trace = " ".join(str(x) for x in per_sec.get(k, []))
        print(f"  {k:24s} {d:7d}  {d/el:8.3f}/s   [{trace}]")
if TRACK:
    print(f"  {'HID input arrived':24s} {sum(hid):7d}  {'(seconds)':>10s}   [{' '.join(map(str, hid))}]")
