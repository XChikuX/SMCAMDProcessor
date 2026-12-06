# Target hardware

Development/testing target for this kext is the user's Hackintosh (verified via CLI on 2026-12-07):

- **ASUS ROG Zephyrus G14 2022** (SMBIOS spoof: `MacPro7,1`)
- CPU: **AMD Ryzen 9 6900HS** "Rembrandt" — Zen 3+, family 0x19 (25) model 0x44 (68) stepping 1, 8C/16T, 24 GB RAM
- dGPU: **AMD Radeon RX 6700S** (Navi 22, device 0x73ff, 8 GB, PCIe x16) — drives the display; RDNA2 iGPU (680M) unsupported/unused
- Storage: WD PC SN735 1TB NVMe (TRIM on); internal disk = `disk0` (EFI `disk0s1`, APFS container `disk1`, NTFS "OS" `disk0s3`)
- OS: **macOS 26.4** (Build 25E246, Darwin/xnu 25.4.0 x86_64), boot args `debug=0x44 -amfipassbeta`, SIP csr-active-config `0x00000803`

## EFI layout (verified 2026-12-07)
- **Boot EFI = internal `disk0s1`**, mounts as `/Volumes/SYSTEM`; OpenCore config at `/Volumes/SYSTEM/EFI/OC/config.plist` (matches running system: boot-args, csr, model). Contains `GA402RJ.BIN` at root → confirms G14 GA402RJ.
- **USB installer EFI = `disk2s1`**, mounts as `/Volumes/EFI` — a mirror copy (identical config + identical kext binaries). `disk2s2` = "Install macOS Tahoe".
- Mounting needs root (`sudo diskutil mount disk0s1`); reads work without root once mounted.

## Deployed kexts (internal EFI, all Enabled=True in config)
- **AMDRyzenCPUPowerManagement 0.7.2** — UUID `E518DA40-95C5-3294-A0E0-7D831B9A825C`, MD5 `91a6090da09960505eb12c539fb69fc7`, built with macOS 12.3 SDK (`DTPlatformVersion 12.3`, `BuildMachineOSBuild 21H1015`) = **upstream trulyspinach release, NOT this fork (0.7.6)**. Same binary on USB EFI.
- SMCAMDProcessor 1.0.1 (upstream), Lilu, VirtualSMC, NootRX, AMFIPass, RadeonSensor, SMCRadeonGPU, AsusSMC, NVMeFix, ECEnabler, SMCBatteryManager, itlwm, VoodooI2C/PS2, USBToolBox, etc.
- Kext order in config: Lilu → VirtualSMC → ... → **AMDRyzenCPUPowerManagement → RadeonSensor → SMCAMDProcessor** (correct dependency order).
- Fork's 0.7.4–0.7.6 sleep-path fixes (spinlock deadlock in `setPowerState(0)`→`dumpPstate()`, userspace-triggerable panics, OOB writes) are **not deployed**.

## Incident docs provenance: NOT this machine
- Both `docs/incidents/*.panic` files are SMBIOS `Macmini8,1` = a MOREFINE S500 mini-PC (16-core Ryzen, macOS 26.6.2, Lexar NM610PRO 2TB NVMe, kext 0.7.2 UUID `6B3B246C-C495-3555-8074-041365033CFC` in the 08-26 panic — a different 0.7.2 build than this machine's). The wake P-state plan references a Ryzen 9 5900HX. No doc mentions Zephyrus/G14/6900HS/MacPro7,1/SN735.
- **However**: this machine runs the same *version* (0.7.2) whose pre-sleep `dumpPstate()` spinlock deadlock that doc documents, so the bug class is relevant even though the incident is not.

## Operational notes
- `kextstat` / `kmutil showloaded` fail on this OS ("Kernel request failed"); use `ioreg -l | grep <bundle>` to see bundle names — but verify the deployed version from the EFI's `Info.plist`, since IORegistry does not expose CFBundleVersion.
- Battery reports emulation quirks (Full Charge 3294 mAh, Cycle 0, "Service Recommended") — SMC battery emulation, not a real hardware fault
- Boot args do NOT include `-amdpdbg` / `-amdpnopchk` → kext debug logging is off
- Desktop SMC chip drivers (IT86XXE / NCT67xx) in this repo target desktop boards; this laptop's EC fan control is not covered by them
