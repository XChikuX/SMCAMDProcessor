# CLAUDE.md

Fork (htmambo) of [trulyspinach/SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor): XNU kernel extension for AMD Zen power management/monitoring on macOS (Hackintosh), plus a VirtualSMC sensor plugin and a monitoring app.

## Components (4 build targets)

- `AMDRyzenCPUPowerManagement/` — main kext (C/C++, kernel-side PM, MSR access, idle callback)
- `SMCAMDProcessor/` — VirtualSMC plugin kext that publishes sensor keys (requires the main kext loaded first)
- `AMD Power Gadget/` — SwiftUI/AppKit monitoring app (PState editor, fan control, graphs)
- `APGLaunchHelper/` — login-item helper embedded in `AMD Power Gadget.app/Contents/Library/LoginItems/`
- `MacKernelSDK/` — git submodule (Acidanthera)

## Build

```bash
./Scripts/build.sh              # deps + all 4 schemes + flatten + zip + summary
./Scripts/build.sh --clean      # full rebuild (what CI runs)
```

- Output: `build/Release/` and `build/Release.zip`; full xcodebuild log at `build/build.log`
- Useful flags: `--configuration Debug`, `--arch x86_64`, `--skip-deps`, `--no-zip`, `--verbose`, `--vsmc-ref <ref>`
- Dependencies (Lilu.kext, VirtualSMC, MacKernelSDK submodule) are prepared automatically. Prebuilt kexts may be placed in `../sdk/` (outside the repo) to avoid network downloads; the script symlinks them in.
- Build order matters: APGLaunchHelper must build before AMD Power Gadget (its CopyFiles phase embeds the helper). `build.sh` already handles this — don't build schemes out of order.
- **Version**: single source of truth is `AMDRYZEN_KEXT_VERSION` in `SMCAMDProcessor.xcodeproj/project.pbxproj` (currently 0.7.6). Never bump `CURRENT_PROJECT_VERSION`/`MARKETING_VERSION` individually.

CI (`.github/workflows/main.yml`, macos-latest) just runs `./Scripts/build.sh --clean` and uploads `build/Release.zip`.

## Conventions & kernel-safety rules

- **English only** in all code, comments, docs, and user-facing strings (codebase was fully translated — do not reintroduce Chinese).
- Comments carry task/issue tags like `// 0.7.6 (T8 / O26):` — preserve these prefixes when editing.
- Never call `IOLog` inside the interrupts-disabled all-core barrier (deadlock); report via flags and log outside the barrier.
- Any value coming from userspace (buffer sizes, scalar inputs, indices) must be bounds/NULL-checked before use — several CVE-class fixes (O31 family) exist; follow the validation pattern in `AMDRyzenCPUPMUserClient.cpp`.
- Per-CPU arrays are fixed-length `XNU_MAX_CPU (64)`; clamp/skip out-of-range `cpu_number()` values.
- Wrap-around/divide-by-zero guards for RAPL energy math live in `updatePackageEnergy()`; external values intentionally unchanged (decision Q1=b) — corrected values only logged under `-amdpdbg`.
- Boot debug flags: `-amdpdbg` (verbose PM/power dual-value logging), `-amdpnopchk` (skip root check for PState editing).
- `pmAMDRyzen.c/h` are C (compiled as C) — keep ABI-safe `int` returns for `extern "C"` symbols.

## Docs

- `docs/Task/README.md` — task index (Active / Archive with status)
- `docs/Task/Active/` — in-progress plans (PM path optimization, wake P-state restore)
- `docs/Task/Archive/YYYY-MM/` — completed plans and root-cause analyses
- `docs/incidents/` — kernel panic records (incl. a checked-in 0.7.4 kext for symbolication)
- New work: add a plan doc under `docs/Task/Active/`, update the index, move to `Archive/` when done.

## Environment notes

- **Target/test machine**: ASUS ROG Zephyrus G14 2022 hackintosh (SMBIOS `MacPro7,1`) — AMD Ryzen 9 6900HS (Rembrandt, Zen 3+, family 0x19 model 0x44, 8C/16T) + 24 GB RAM + Radeon RX 6700S (Navi 22, `0x73ff`, drives the display; RDNA2 iGPU unsupported). Runs macOS 26.4 (Darwin 25.4.0) with boot args `debug=0x44 -amfipassbeta`, SIP `0x803`. Both project kexts load here (verified via IORegistry); note `kextstat`/`kmutil showloaded` error out on this OS — use `ioreg` to check kext state. The panic records in `docs/incidents/` come from this machine. It is a laptop: laptop EC fan control — do not assume desktop SMC chip behavior (NCT/ITE) applies.
- Deployment targets: kexts 10.13/10.15, apps 11.3; Swift 5; bundle IDs `wtf.spinach.*`
- Building requires macOS + Xcode (`xcodebuild`); kexts are x86_64 AMD Zen only
- Do not run the kexts on a system that matters; test on a Hackintosh with EFI backup
