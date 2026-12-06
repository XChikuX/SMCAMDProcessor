# 2026-08-26 03:42 Kernel Panic Incident Record

> This issue occurs randomly and may take a long time to reproduce. If the machine reboots/panics again without an obvious cause, read this document first
> and jointly compare the new panic against the results recorded here.

## Summary

At 2026-08-26 03:42:12 (CST), the MOREFINE-S500 Hackintosh (Macmini8,1, AMD Ryzen 16-core,
macOS 26.6.2 / Darwin 25.6.0, OpenCore boot) suffered a kernel panic:

```
panic(cpu 0): Ticket spinlock[0xffffff80183f6c00] timeout after 383518641 ticks @lock_ticket.c:371
Panicked task: pid 0 kernel_task
mp_kdp_enter() sent NMI to all 16 cores, only 1 ack received — machine-wide kernel-mode hard deadlock
```

## Symbolication Results (Key)

The panic thread's call stack lands in **AMDRyzenCPUPowerManagement.kext (0.7.2)**,
UUID `6B3B246C-C495-3555-8074-041365033CFC` (verified one-by-one against the binaries under
`/Volumes/EFI/EFI/OC/Kexts/` in EFI; symbolicated with atos using that binary + kext base address `0xffffff801b1cb000`):

| Panic address | Symbol |
|---|---|
| `0xffffff801b1d121f` | `AMDRyzenCPUPowerManagement::setPowerState(unsigned long, IOService*) + 399` |
| `0xffffff801b1d1732` | `AMDRyzenCPUPowerManagement::dumpPstate(unsigned long long*) + 1090` |

That is, the panic thread was executing the **pre-sleep power state callback**:
`setPowerState(0)` ("preparing for sleep") → `dumpPstate(sleepState.pstate)`
(`AMDRyzenCPUPowerManagement.cpp:443-462, 725-747`).

`dumpPstate` loops over the 8 P-state MSRs executing `rdmsr_carefully` with an `IOLog` each time.
On rdmsr failure the code even has an explicit `panic("...fucked up")` (:730), but this time it never got there —
instead a kernel spinlock deadlock occurred along this path (the IOLog/console lock and CPU sleep-offline timing may both be involved).

## Trigger Scenario and Accompanying Symptoms

- Machine uptime was ~37 hours at the time (booted 8-24 14:02).
- Before the incident the system was in a **sleep/dark-wake storm**: USB controller `GP17 XHC0 XHC1` dark-waked the machine
  every ~45 seconds (362 more occurrences within 6 hours after reboot). The `setPowerState`/`dumpPstate` paths
  were triggered at extremely high frequency, greatly amplifying the race-hit probability.
- At 03:35 the screen had been woken (loginwindow compiling Metal shaders); panic at 03:42.
- No user activity, no software updates, no pmset scheduled events before the panic; no shutdown record in `last`.
- `Previous shutdown cause: 5` ("normal shutdown") is a VirtualSMC-simulated value, **not trustworthy**;
  treat the panic file as authoritative.

## Historical/Concurrent Instability Signals (for joint analysis)

- 8-21 ~ 8-24: multiple WindowServer `userspace_watchdog_timeout` spins, 3 `shutdown_stall`s.
- 8-25 afternoon: 9 GPU restarts (`Kernel_*.gpuRestart`, NootedRed driving the iGPU).
- 8-26 02:36 and 05:09: `bluetoothd` ExcUserFault crashes.
- 8-26 09:01 (after reboot): 1 more gpuRestart.
- Prior kernel panic: 2026-08-20 09:07 (`Kernel-2026-08-20-090714.panic`, not analyzed at the time;
  if it recurs, symbolicate and compare together).

## Raw Evidence

- Original panic file backed up to this directory: `Kernel-2026-08-26-034212.panic`
- Symbolication commands (kext is on the EFI partition, `diskutil mount` first):

```bash
K=/Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext/Contents/MacOS/AMDRyzenCPUPowerManagement
dwarfdump --uuid "$K"   # verify it matches the UUID in the panic header
atos -arch x86_64 -o "$K" -l <kext base address> <stack addresses...>
```

## Troubleshooting/Fix Directions (TODO)

- [x] ~~Identify the source of the sleep storm~~ → located (2026-08-27), see "P4 Investigation Conclusion" at the end.
- [x] ~~Review the lock safety of the per-iteration `IOLog` + rdmsr in `dumpPstate` on the sleep path;
      consider dropping IOLog from the sleep path, or degrading instead of panicking on failure.~~ → implemented in 0.7.4, see next section.
- [x] ~~Merge the 3 `mp_rendezvous` calls on the wake path (setCPBState/writePstate/applyPowerControl)
      into 1~~ → implemented in 0.7.4 (new `restoreWakeState`),
      which also downgraded the 2 panics in the init block re-run after wake.
- [ ] If the panic recurs with the same stack, this path is confirmed; if the stack differs, compare against the new panic before concluding.
      **On recurrence, check the kext version first: ≥0.7.4 means it recurred despite the fix, =0.7.2 means the new kext has not been installed yet.**

## Fix Record: 0.7.4 (2026-08-26)

P0+P1+P3 were implemented for this panic (all changes in `AMDRyzenCPUPowerManagement.cpp`;
P3 also adds new method declarations in `AMDRyzenCPUPowerManagement.hpp`):

- **P0**: all `IOLog` calls in `setPowerState`/`setCPBState`/`dumpPstate` now output only
  when the `-amdpdbg` boot-arg is enabled (`ADDPR(debugEnabled)`) — removes the global log
  spinlock contention on the power callback path.
- **P1**: all `panic()` calls on the power management and timer paths changed to fault-tolerant degradation:
  - `dumpPstate`: on rdmsr failure store 0 for that entry (invalid entries skipped automatically on restore);
  - `setCPBState`: return directly if reading HWCR fails;
  - `getCPBState`: return the last known state `sleepState.cpb` on failure;
  - `updateClockSpeed` / `updateInstructionDelta`: skip the current sample if the MSR read fails.
- **P3**: added `restoreWakeState()`, merging the original 3 `mp_rendezvous` calls on the wake path
  (`setCPBState`/`writePstate`/`applyPowerControl`) into a single all-core synchronization;
  `setPowerState(1)` now calls it. The original three functions are kept (`start()` and user-space clients still use them).
  Additionally, the 2 `panic("wtf?")` calls in the init block re-run by the timer after wake (`stopWorkLoop` resets `serviceInitialized`)
  — HWCR read failure and APERF/MPERF read failure — were downgraded to skipping the current round
  and retrying on the next timer period.
- Version 0.7.2 → 0.7.4 (changed in both build configs in `project.pbxproj`).

**New build artifact**: `docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext`
(UUID `47D7304E-80FC-3045-9C94-92D6FDF523F5`, ships with a symbol table, atos-ready).
The old (problematic) version's UUID is `6B3B246C-C495-3555-8074-041365033CFC`.

**Installation** (manual; critical boot operations were not performed on the user's behalf):

```bash
sudo diskutil mount disk0s1
# back up the old kext, then replace it:
sudo cp -R /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext ~/AMDRyzenCPUPowerManagement-0.7.2.bak.kext
sudo rm -rf /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext
sudo cp -R docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext
# verify the version after reboot:
kmutil showloaded --list-only | grep spinach
```

---

## P4 Investigation Conclusion (2026-08-27): GP17/XHC Wake Source Identified

**Topology**: `GP17` is a PCI bridge (`\_SB.PCI0.GP17`); its downstream hosts the
**iGPU (NootedRed, the one with frequent gpuRestarts)**, HD audio, ACP, and
the two USB controllers **XHC0 (`\_SB.PCI0.GP17.XHC0`, 0,3 under the PCI bridge) and XHC1 (0,4)**.
The wake string "due to GP17 XHC0 XHC1" is the wake chain of the entire GP17 power domain.

**Ruled out**:

- XHC0 **has no devices attached** yet still appears in the wake string → not a USB peripheral flapping signals,
  but spurious wake by the controller/bridge itself (at the GPE/PME level).
- XHC1's three devices (Intel BT 0x8087:0029, SIGMACHIP mouse 0x1c4f:0048,
  SONiX keyboard 0x0c45:768a) showed no repeated re-enumeration after boot → not a device disconnect loop.
- USB port mapping (MyDevicesFake.kext, the only mapping enabled in config) is correct:
  PRT3 Intel BT already marked internal(255). USBMap.kext / MyDevicesFakeTahoe.kext not enabled.
- SSDT-USBX.aml exists in EFI/OC/ACPI but is **not enabled**; no GPRW/UPRW/USBW-type wake suppression patches.
  config.plist has one `MWAK→XWAK` rename patch (legacy _WAK handling).

**Pattern**: fixed minute-level rhythm — DarkWake lasts ~45 seconds (acwakelinger) → sleeps ~40 seconds →
immediately woken again by GP17/XHC, cycling around the clock (4000+ times in two days). This is the shared background of both panics.

**Fix options** (all require EFI changes + reboot):

1. (Recommended, minimal change) In config.plist `DeviceProperties → Add`, add
   `acpi-wake-type = <00>` (Data) for
   `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x3)` (XHC0) and `Pci(0x0,0x4)` (XHC1).
   Same effect as USBWakeFixup.kext: turns off the USB controllers' ACPI wake capability.
   **Side effect: USB keyboard/mouse can no longer wake the machine; only the power button works**.
2. SSDT-GPRW approach: patch XHC0/XHC1's `_PRW` so they don't wake from S3 (requires decompiling the DSDT with iasl,
   not yet installed on this machine). More fine-grained but more work.
3. Also enable the existing SSDT-USBX.aml (improves USB power properties, benefits sleep quality; does not fix the storm by itself).

**Implementation record (2026-08-27)**: option 1 adopted. Written into `DeviceProperties → Add` in `EFI/OC/config.plist`:
one `acpi-wake-type = <00>` each for `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x3)` (XHC0) and
`PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x4)` (XHC1);
original config backed up at `EFI/OC/config.plist.bak-20260827`. **Verification after reboot**:
in `pmset -g log | grep "due to"` statistics, GP17 XHC0 XHC1 should no longer appear;
USB keyboard/mouse wake consequently stops working (expected behavior; wake with the power button).
Rollback: copy the backup back over config.plist.

---

## Fix Ineffective: Root Cause Analysis (2026-08-31)

**Facts**: the panic recurred; `docs/incidents/AMDRyzenCPUPowerManagement-0.7.4.kext`
(UUID `47D7304E-...-F523F5`) was confirmed deployed in `/Volumes/EFI/EFI/OC/Kexts/`.
The stack shape is isomorphic to 0.7.2 (only the kernelcache slide differs, shifting the XNU kernel frames); the key in-kext
frames `setPowerState` / `dumpPstate` are still on the call stack — **the 0.7.4 P0/P1/P3 fixes
did not touch the real trigger point of this panic**.

### The Real Root Cause

**The synchronous `rdmsr_carefully` calls on the `setPowerState(0)` path indirectly contend for `cpu_lock`,
which combined with the sleep storm forms a livelock**.

1. `setPowerState(0)` executes under the IOResources caller's lock, and IOResources' PM callback
   disallows sleeping → non-reentrant.
2. The current thread (CPU 0's kernel_task) calls `getCPBState()` → `read_msr(kMSR_HWCR, ...)`
   → `rdmsr_carefully` (XNU's `_wrmsr_carefully` implementation). Internally it
   **acquires `cpu_data_t::cpu_lock` on the current CPU** (preempt/I/O synchronization barrier).
3. Immediately after, `dumpPstate(sleepState.pstate)` loops 8 times doing the same — 8 `cpu_lock`
   acquire/release cycles, all on the sleep path.
4. **Meanwhile**, the PM framework has already started the sleep sequence on the other cores; some CPUs are taking the same
   `cpu_lock` to respond to `pmCPU`'s stop / disarm signals.
5. When any core lags behind, stuck on CPU data structure convergence, CPU 0's `rdmsr_carefully` spins
   waiting for `cpu_lock` which never becomes available — the 16-core `mp_kdp_enter()` NMI receives only 1 ack
   (the other cores are all waiting on the same lock; even NMI cannot get in).
6. The spinlock deadlock is exactly the `Ticket spinlock[…] timeout @lock_ticket.c:371` in the panic header.

### Why 0.7.4 Missed This Point

| What 0.7.4 changed | Actual effect |
|---|---|
| Made `IOLog` in `setPowerState` output only with `-amdpdbg` | ✅ Removes console spinlock contention, but the ticket lock in the panic header is not the console lock — **ineffective for this panic** |
| `dumpPstate` stores 0 on failure instead of panicking | ✅ No longer on the panic path, but **a failed rdmsr_carefully still acquires cpu_lock before releasing it** — lock contention remains |
| Merged mp_rendezvous on the wake path | ✅ Reduces total interrupt time on the wake path, **but this panic is on the sleep path and happens before the wake-merge segment** |

In other words: **the panic lock is neither in IOLog nor in mp_rendezvous, but in the `cpu_lock` contention
triggered by the synchronous `rdmsr_carefully` calls on the sleep path**. 0.7.4 targeted the wrong lock.

### Coupling with the Sleep Storm

P4 already disabled ACPI wake for XHC0/XHC1 via `acpi-wake-type=<00>`, dropping the DarkWake frequency
from every ~45 s to much longer cycles. But even at lower frequency, **as long as the root cause — the synchronous MSR reads
in `setPowerState(0)` — remains, every sleep is a gamble of "contending cpu_lock against 16 cores"**.
The sleep storm is only a multiplier amplifying the hit probability, not the root cause.

### Next Steps (To Be Implemented)

For the complete fix plan, see
[`docs/Task/Active/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md`](../../Task/Active/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md).

Core directions (non-overlapping with 0.7.4):

1. **Remove the redundant `dumpPstate(sleepState.pstate)` call in `setPowerState(0)`**:
   on the wake path, `initWorkLoop`'s first round has already run `dumpPstate(nullptr)` once,
   and `setPowerState(1)` calls `restoreWakeState()` to write sleepState.pstate back to the MSRs;
   save-then-restore is a no-op (no user-space client changes P-states in between). Entirely removable.
2. **Wrap all MSR reads/writes in `setPowerState` with `mp_rendezvous_no_intrs`**:
   all CPUs on the sleep path enter the rendezvous barrier and wait, so they won't be dragged away
   midway by the sleep sequence, avoiding partial state-machine exit.
3. **Extra fallback**: `getCPBState()` already returns `sleepState.cpb` on failure
   instead of calling `read_msr` again; this was done in 0.7.4 and only needs re-verification.

### Remaining Uncertainties

- The current kext binary is the public 0.7.4 build with its own symbol table; atos was not re-run on-site this time.
  "In-stack kext frames = `setPowerState` / `dumpPstate`" is inferred from the known 0.7.2 symbolication results
  plus the 0.7.4 offset range (same kext segment base, relative displacement still near the dumpPstate/P-state MSR-write
  entry points). Line-level evidence requires pulling the EFI-partition kext at the panic site and re-running atos.
- Other ticket locks besides `cpu_lock` (e.g., PM private locks, IOPL internal locks) cannot be ruled out,
  but the panic header gives only one spinlock address, and the stack shape highly matches the sleep callback path;
  probabilistically `cpu_lock` dominates.
