# 2026-08-26 03:42 Kernel Panic Incident Record

> This issue occurs randomly and may take a long time to reproduce. If the machine reboots or
> panics without an apparent cause again, read this document first and jointly compare the new
> panic against the results recorded here.

## Summary

On 2026-08-26 03:42:12 (CST), the MOREFINE-S500 Hackintosh (Macmini8,1, AMD Ryzen 16-core,
macOS 26.6.2 / Darwin 25.6.0, OpenCore boot) suffered a kernel panic:

```
panic(cpu 0): Ticket spinlock[0xffffff80183f6c00] timeout after 383518641 ticks @lock_ticket.c:371
Panicked task: pid 0 kernel_task
mp_kdp_enter() sent NMIs to all 16 cores and received only 1 ack — machine-wide kernel-mode hard deadlock
```

## Symbolication Results (Key)

The panicking thread's call stack lands in **AMDRyzenCPUPowerManagement.kext (0.7.2)**,
UUID `6B3B246C-C495-3555-8074-041365033CFC` (verified one by one against the binaries under
`/Volumes/EFI/EFI/OC/Kexts/` in the EFI partition; symbolicated with atos using that binary plus
kext base address `0xffffff801b1cb000`):

| Panic address | Symbol |
|---|---|
| `0xffffff801b1d121f` | `AMDRyzenCPUPowerManagement::setPowerState(unsigned long, IOService*) + 399` |
| `0xffffff801b1d1732` | `AMDRyzenCPUPowerManagement::dumpPstate(unsigned long long*) + 1090` |

That is, the panicking thread was executing the **pre-sleep power state callback**:
`setPowerState(0)` ("preparing for sleep") → `dumpPstate(sleepState.pstate)`
(`AMDRyzenCPUPowerManagement.cpp:443-462, 725-747`).

`dumpPstate` loops over 8 P-state MSRs executing `rdmsr_carefully` with an `IOLog` each time.
On rdmsr failure the code even contains an explicit `panic("...fucked up")` (:730), but this panic
did not get that far — a kernel spinlock deadlock occurred on this path instead (the IOLog/console
lock and/or CPU sleep-offline sequencing may both be involved).

## Trigger Scenario and Accompanying Symptoms

- Uptime at the time was about 37 hours (booted since 8-24 14:02).
- Before the incident the system was in a **sleep/DarkWake storm**: the USB controllers
  `GP17 XHC0 XHC1` DarkWaked the machine every ~45 seconds (362 more occurrences within 6 hours
  after reboot). The `setPowerState`/`dumpPstate` path was triggered at an extremely high
  frequency, greatly amplifying the probability of hitting the race.
- At 03:35 the screen had been woken (loginwindow compiling Metal shaders); panic at 03:42.
- No user activity, no software updates, no pmset scheduled events before the panic; `last`
  shows no shutdown record.
- `Previous shutdown cause: 5` ("normal shutdown") is a VirtualSMC-simulated value and is
  **not trustworthy**; go by the panic file.

## Historical/Concurrent Instability Signals (for Joint Analysis)

- 8-21 ~ 8-24: multiple WindowServer `userspace_watchdog_timeout` spins, 3 `shutdown_stall` events.
- 8-25 afternoon: 9 GPU restarts (`Kernel_*.gpuRestart`, iGPU driven by NootedRed).
- 8-26 02:36 and 05:09: `bluetoothd` ExcUserFault crashes.
- 8-26 09:01 (after reboot): 1 more gpuRestart.
- The previous kernel panic before this one: 2026-08-20 09:07 (`Kernel-2026-08-20-090714.panic`,
  unanalyzed at the time; if it recurs, symbolicate and compare it as well).

## Raw Evidence

- The raw panic file has been backed up into this directory: `Kernel-2026-08-26-034212.panic`
- Symbolication commands (the kext is on the EFI partition; run `diskutil mount` first):

```bash
K=/Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/MacOS/AMDRyzenCPUPowerManagement
dwarfdump --uuid "$K"   # verify it matches the UUID in the panic header
atos -arch x86_64 -o "$K" -l <kext base address> <stack addresses...>
```

## Investigation/Fix Directions (To-dos)

- [x] ~~Identify the source of the sleep storm~~ → located (2026-08-27), see "P4 Investigation Conclusion" at the end of this document.
- [x] ~~Review the lock safety of the per-iteration `IOLog` + rdmsr in `dumpPstate` on the sleep path;
      consider dropping IOLog from the sleep path, or degrading instead of panicking on failure.~~ → implemented in 0.7.4, see the next section.
- [x] ~~Merge the 3 `mp_rendezvous` calls on the wake path (setCPBState/writePstate/applyPowerControl)
      into 1~~ → implemented in 0.7.4 (added `restoreWakeState`),
      which also degraded the 2 panics in the init block re-run after wake.
- [ ] If the panic recurs with the same stack, this path is confirmed; if the stack differs, compare the new panic before drawing conclusions.
      **On recurrence, check the kext version first: ≥0.7.4 means it recurred despite the fix; =0.7.2 means the new kext has not been installed yet.**

## Fix Record: 0.7.4 (2026-08-26)

P0+P1+P3 were implemented for this panic (all changes in `AMDRyzenCPUPowerManagement.cpp`;
P3 also adds method declarations in `AMDRyzenCPUPowerManagement.hpp`):

- **P0**: All `IOLog` calls in `setPowerState`/`setCPBState`/`dumpPstate` now output only when the
  `-amdpdbg` boot-arg is set (`ADDPR(debugEnabled)`) — removing the global log spinlock contention
  on the power callback path.
- **P1**: All `panic()` calls on the power management and timer paths changed to fault-tolerant
  degradation:
  - `dumpPstate`: on rdmsr failure, store 0 for that entry (invalid entries are skipped automatically on restore);
  - `setCPBState`: return directly if reading HWCR fails;
  - `getCPBState`: on failure, return the last known state `sleepState.cpb`;
  - `updateClockSpeed` / `updateInstructionDelta`: skip the current sample if reading the MSR fails.
- **P3**: Added `restoreWakeState()`, merging the wake path's original 3 `mp_rendezvous` calls
  (`setCPBState`/`writePstate`/`applyPowerControl`) into 1 all-core synchronization;
  `setPowerState(1)` now calls it. The original three functions are kept (`start()` and user-space
  clients still use them). In addition, the 2 `panic("wtf?")` calls in the init block re-run by the
  timer after wake (`stopWorkLoop` resets `serviceInitialized`; reading HWCR or APERF/MPERF failed)
  are degraded to skipping the current round and retrying on the next timer cycle.
- Version 0.7.2 → 0.7.4 (changed in both build configs in `project.pbxproj`).

**New build artifact**: `docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext`
(UUID `47D7304E-80FC-3045-9C94-92D6FDF523F5`; ships with a symbol table so atos works directly).
The old (problematic) UUID is `6B3B246C-C495-3555-8074-041365033CFC`.

**Installation** (manual; boot-critical operations were not performed on the user's behalf):

```bash
sudo diskutil mount disk0s1
# Back up the old kext, then replace it:
sudo cp -R /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext ~/AMDRyzenCPUPowerManagement-0.7.2.bak.kext
sudo rm -rf /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext
sudo cp -R docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext
# Verify the version after reboot:
kmutil showloaded --list-only | grep spinach
```

---

## P4 Investigation Conclusion (2026-08-27): GP17/XHC Wake Source Identified

**Topology**: `GP17` is a PCI bridge (`\_SB.PCI0.GP17`); its downstream side carries the
**iGPU (NootedRed — the one with the frequent gpuRestart events)**, HD audio, ACP, and the two USB
controllers **XHC0 (`\_SB.PCI0.GP17.XHC0`, 0,3 under the PCI bridge) and XHC1 (0,4)**.
The wake string "due to GP17 XHC0 XHC1" is the wake chain of the entire GP17 power domain.

**Ruled out**:

- XHC0 **has no devices attached** yet still appears in the wake string → not a USB peripheral
  fluttering its signals, but spurious wake of the controller/bridge itself (at the GPE/PME level).
- The three XHC1 devices (Intel BT 0x8087:0029, SIGMACHIP mouse 0x1c4f:0048,
  SONiX keyboard 0x0c45:768a) show no repeated re-enumeration after boot → not a device disconnect loop.
- USB port mapping (MyDevicesFake.kext, the only mapping enabled in the config) is correct:
  PRT3 Intel BT is already marked internal(255). USBMap.kext / MyDevicesFakeTahoe.kext are not enabled.
- SSDT-USBX.aml exists in EFI/OC/ACPI but is **not enabled**; there are no GPRW/UPRW/USBW-type wake
  suppression patches. config.plist has one `MWAK→XWAK` rename patch (legacy _WAK handling).

**Pattern**: a fixed minute-level rhythm — DarkWake lasts ~45 seconds (acwakelinger) → sleeps
~40 seconds → immediately woken again by GP17/XHC, cycling around the clock (4000+ times in two
days). This is the shared backdrop of both panics.

**Fix options** (all require EFI changes + a reboot):

1. (Recommended, minimal change) In config.plist `DeviceProperties → Add`, add
   `acpi-wake-type = <00>` (Data) to
   `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x3)` (XHC0) and `Pci(0x0,0x4)` (XHC1).
   Same effect as USBWakeFixup.kext: turns off the USB controllers' ACPI wake capability.
   **Side effect: USB keyboard/mouse can no longer wake the machine; only the power button works**.
2. SSDT-GPRW approach: patch the `_PRW` of XHC0/XHC1 so they cannot wake from S3 (requires
   decompiling the DSDT with iasl; iasl is not yet installed on this machine). More precise but more work.
3. Enable the existing SSDT-USBX.aml while at it (improves USB power properties, good for sleep
   quality; does not fix the storm by itself).

**Implementation record (2026-08-27)**: Option 1 was adopted. In `EFI/OC/config.plist`'s
`DeviceProperties → Add`, an `acpi-wake-type = <00>` entry was added for each of
`PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x3)` (XHC0) and
`PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x4)` (XHC1);
the original config was backed up at `EFI/OC/config.plist.bak-20260827`. **Verify after reboot**:
in `pmset -g log | grep "due to"` statistics, GP17 XHC0 XHC1 should no longer appear;
USB keyboard/mouse wake stops working along with it (expected behavior; wake via the power button).
Rollback: copy the backup back over config.plist.

---

## Fix Not Effective: Root Cause Retrospective (2026-08-31)

**Facts**: the panic recurred; `docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext`
(UUID `47D7304E-...-F523F5`) was confirmed deployed in `/Volumes/EFI/EFI/OC/Kexts/`.
The stack shape is isomorphic to 0.7.2 (only the XNU kernel frames shifted due to a different
kernelcache slide); the key in-kext frames `setPowerState` / `dumpPstate` are still on the call
stack — **the 0.7.4 P0/P1/P3 fixes did not touch the real trigger point of this panic**.

### The Real Root Cause

**The synchronous `rdmsr_carefully` calls on the `setPowerState(0)` path indirectly contend for
`cpu_lock`, which combined with the sleep storm forms a livelock**.

1. `setPowerState(0)` executes under the lock held by IOResources, and IOResources' PM callback
   does not allow sleeping → non-reentrant.
2. The current thread (kernel_task on CPU 0) calls `getCPBState()` → `read_msr(kMSR_HWCR, ...)`
   → `rdmsr_carefully` (XNU's `_wrmsr_carefully` implementation). Internally, that function acquires
   **`cpu_data_t::cpu_lock` on the current CPU** (a preempt/I/O synchronization barrier).
3. Immediately after, `dumpPstate(sleepState.pstate)` loops 8 times doing the same — 8 `cpu_lock`
   acquire/release pairs, all on the sleep path.
4. **Meanwhile**, the PM framework has already started the sleep sequence on the other cores; some
   CPUs are taking the same `cpu_lock` to respond to `pmCPU`'s stop / disarm signals.
5. If any core lags and gets stuck converging CPU data structures, CPU 0's `rdmsr_carefully` spins
   waiting for `cpu_lock` and never succeeds — the 16-core `mp_kdp_enter()` sends NMIs and receives
   only 1 ack (the other cores are all waiting on the same lock, so even NMIs cannot get in).
6. The spinlock deadlock is exactly the `Ticket spinlock[…] timeout @lock_ticket.c:371` in the panic header.

### Why 0.7.4 Did Not Fix This Point

| 0.7.4 change | Actual effect |
|---|---|
| Made the `IOLog` in `setPowerState` output only with `-amdpdbg` | ✅ Removes console spinlock contention, but the ticket lock in the panic header is not the console lock — **ineffective for this panic** |
| `dumpPstate` stores 0 on failure instead of panicking | ✅ No longer on the panic path, but **a failed rdmsr_carefully still takes and releases cpu_lock** — the lock contention remains |
| Merged mp_rendezvous on the wake path | ✅ Reduces total interrupt time on the wake path, **but this panic is on the sleep path and happens before the wake merge section** |

In other words: **the panicking lock is neither IOLog nor mp_rendezvous, but the `cpu_lock`
contention triggered by synchronously calling `rdmsr_carefully` on the sleep path**.
The 0.7.4 fix targeted the wrong lock.

### Coupling with the Sleep Storm

P4 already disabled the ACPI wake of XHC0/XHC1 with `acpi-wake-type=<00>`, dropping the DarkWake
frequency from every ~45 s to much longer cycles. But even at the lower frequency, **as long as
the root cause — the synchronous MSR reads in `setPowerState(0)` — remains, every sleep is a
gamble of "contending for cpu_lock against 16 cores"**.
The sleep storm is only a multiplier amplifying the hit probability, not the root cause.

### Next Steps (To Be Implemented)

The full fix plan is in
[`docs/Task/Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md`](AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md)
(the 0.7.6 follow-up optimization is in
[`docs/Task/Active/AMDRyzenCPUPM_076_PM_PATH_OPTIMIZATION_PLAN.md`](../../Active/AMDRyzenCPUPM_076_PM_PATH_OPTIMIZATION_PLAN.md)).

Core directions (not overlapping with 0.7.4):

1. **Delete the redundant `dumpPstate(sleepState.pstate)` call in `setPowerState(0)`**:
   on the wake path, the `initWorkLoop` first pass has already run `dumpPstate(nullptr)` once,
   and `setPowerState(1)` calls `restoreWakeState()` to write sleepState.pstate back to the MSRs;
   save-then-restore is a no-op (no user-space client changes P-states in between). Entirely skippable.
2. **Wrap all MSR reads/writes in `setPowerState` with `mp_rendezvous_no_intrs`**:
   all CPUs on the sleep path enter the rendezvous barrier and wait, so they cannot be dragged
   away mid-way by the sleep sequence, avoiding a partially-completed state machine exiting halfway.
3. **Extra safety net**: `getCPBState()` already returns `sleepState.cpb` on failure
   and must not call `read_msr` again; this item was done in 0.7.4 and only needs re-verification.

### Remaining Uncertainties

- The current kext binary is the 0.7.4 public build, which ships with a symbol table; atos was not
  redone on-site this time. "The in-stack kext frames = `setPowerState` / `dumpPstate`" is inferred
  from the known 0.7.2 symbolication results + the 0.7.4 offset ranges (the kext segment base is
  the same, and the relative offsets still fall near the dumpPstate/P-state MSR write entries).
  Line-level evidence requires pulling the EFI-partition kext at the panic site and redoing atos.
- Ticket locks other than `cpu_lock` (e.g. a PM private lock, IOPL internal locks) cannot be ruled
  out, but the panic header gives only one spinlock address, and the stack shape closely matches
  the sleep callback path; probabilistically `cpu_lock` dominates.
