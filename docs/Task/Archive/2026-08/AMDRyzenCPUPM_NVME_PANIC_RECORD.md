# 2026-08-27 NVMe Panic Incident Record

> Related incident: `2026-08-26-kernel-panic.md` (spinlock deadlock, AMDRyzenCPUPowerManagement).
> This one has a **different root cause**, but the same triggering environment (sleep storm + Standby transitions).

## Summary

- **Panic time ≈ 2026-08-27 06:27** (during or immediately after a "DarkWake from **Standby**"
  at 06:27:05; the pmset log breaks off after this. The 70314s uptime in the panic header is
  mach_absolute time and excludes sleep duration, so it cannot be converted directly to wall-clock time).
- After the panic the machine stayed on site and did not auto-reboot, rebooting only around
  **09:00** (`last` shows no shutdown record).
- The kext had already been swapped to **0.7.4** (`kmutil` confirmed UUID 47D7304E-… matches the
  fix build); **the 08-26 spinlock deadlock did not recur** — the call stack this time contains no
  AMDRyzenCPUPowerManagement at all.

## Panic Content

```
panic(cpu 0): nvme: "3rd party NVMe controller. Command timeout. Write.
  MODEL=Lexar SSD NM610PRO 2TB FW=9442 ... CSTS=0x1" @IONVMeController.cpp:5848
Panicked task: kernel_task
Kext in backtrace: com.apple.iokit.IONVMeFamily(2.1)
```

In short: during wake, a write command to the **Lexar NM610PRO 2TB (disk0, Windows + data
partitions)** — a drive other than the system disk — timed out, and IONVMeFamily panicked
deliberately. macOS handles unrecoverable errors on internal NVMe drives by panicking, even when
the affected drive is not the boot disk.

## Scene Environment (Shared Triggers with the 08-26 Incident)

- The sleep/wake storm was still ongoing: GP17 XHC0 XHC1 DarkWaked the machine every ~1 minute;
  it had just woken from Standby before the panic (WakeTime 10.975s, clearly long).
- Each Standby/wake cycle = one NVMe power cycle — a high-risk operation for an entry-level
  DRAM-less drive.

## Lexar NM610PRO Health Data (smartctl, 2026-08-27)

- Critical Warning 0x00, 0 media errors, 100% spare blocks, 24% life used
- Temperature normal (41°C); 98.8TB written / 88.3TB read
- **Unsafe Shutdowns: 562** (consistent with this machine's long history of panics/hard hangs)
- Error Log Entries: 69 (`smartctl -l error` did not decode the details)
- Firmware FW=9442

## Investigation/Fix Directions

- [ ] **Update the Lexar firmware** (FW=9442; requires the Lexar tool under Windows) —
      firmware bugs on entry-level DRAM-less drives are a common cause of such timeouts.
- [ ] Reduce NVMe power-cycle frequency:
      - `sudo pmset -a disksleep 0` (currently 10 minutes);
      - evaluate disabling standby (`sudo pmset -a standby 0`) to reduce deep power transitions.
- [ ] Address the GP17/XHC sleep storm (see P4 in the 08-26 record) — the shared backdrop of both
      panics; priority raised.
- [ ] If it recurs: consider the PCIe link layer (ASPM; OC can set the `pci-aspm-default=0`
      device-property on the NVMe device), or suspect the drive itself.
- [ ] Data protection: this drive has had 562 unsafe shutdowns; confirm important data is backed up.

## Raw Evidence

- Raw panic file: in this directory, `Kernel-2026-08-27-090106.panic`
