# Target hardware

Development/testing target for this kext is the user's Hackintosh (verified via CLI on 2026-12-07):

- **ASUS ROG Zephyrus G14 2022** (SMBIOS spoof: `MacPro7,1`)
- CPU: **AMD Ryzen 9 6900HS** "Rembrandt" — Zen 3+, family 0x19 (25) model 0x44 (68) stepping 1, 8C/16T, 24 GB RAM
- dGPU: **AMD Radeon RX 6700S** (Navi 22, device 0x73ff, 8 GB, PCIe x16) — drives the display; RDNA2 iGPU (680M) unsupported/unused
- Storage: WD PC SN735 1TB NVMe (TRIM on)
- OS: **macOS 26.4** (Build 25E246, Darwin/xnu 25.4.0 x86_64), boot args `debug=0x44 -amfipassbeta`, SIP csr-active-config `0x00000803` (untrusted kexts + unrestricted FS + unauthenticated root)
- Kexts confirmed loaded in IORegistry: AMDRyzenCPUPowerManagement, SMCAMDProcessor, Lilu, VirtualSMC
- `kextstat` / `kmutil showloaded` fail on this OS ("Kernel request failed"); use `ioreg -l | grep <bundle>` to verify kext load state
- Battery reports emulation quirks (Full Charge 3294 mAh, Cycle 0, "Service Recommended") — SMC battery emulation, not a real hardware fault report
- Boot args do NOT include `-amdpdbg` / `-amdpnopchk` → kext debug logging is off by default
- All panic records under `docs/incidents/` were captured on this machine
- Implication: desktop SMC chip drivers (IT86XXE / NCT67xx) in this repo target desktop boards; fan behavior on this laptop's EC is not covered by them
