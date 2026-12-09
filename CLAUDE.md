# CLAUDE.md

Fork (XChikuX, via htmambo) of [trulyspinach/SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor): XNU kernel extension for AMD Zen power management/monitoring on macOS (Hackintosh), plus a VirtualSMC sensor plugin and a monitoring app.

## Components (4 build targets)

- `AMDRyzenCPUPowerManagement/` — main kext (C/C++, kernel-side PM, MSR access, idle callback)
- `SMCAMDProcessor/` — VirtualSMC plugin kext that publishes sensor keys (requires the main kext loaded first)
- `AMD Power Gadget/` — SwiftUI/AppKit monitoring app (PState editor, fan control, graphs). One main window (`PowerToolViewController`, storyboard ID `AMDPowerTool`): CPU controls on the left, a `MetricGraphGrid` of Frequency/Temperature/Power/Fan graphs on the right (FR-A10; the old separate Gadget window is gone). Entry point is `main.swift` (no `@NSApplicationMain`); it also handles the elevated `--apg-asussmc-write` re-launch.
- `AMD Power Gadget/ASUS/` — AsusSMC integration (separate kext, not in this repo): AppleSMC key access (`ASCL`, `F0Ac/F1Ac`, `FC0R-FC2R/FCST`, `FG0R-FG2R/FGST`) and the ASUS Controls window. Curve read keys are ordered Balanced, Silent, Turbo. Writes need root: they go through the root helper (`Privileged/PrivilegedHelper.swift`, installed once with an admin prompt, handles `ASMC`, `FAN`, `PSTATE`, `ENABLEPSTATE`, `PPM`, `LPM`), and fall back to an admin prompt per write. Core Performance Boost always uses a per-write admin prompt. The app reuses any installed helper whose PING reports the current `PrivilegedHelper.protocolVersion`: bump it whenever helper-side behaviour changes (commands, `AsusFanPolicy`, the fan keeper), or the installed helper keeps running the old code (FR-H3). Fan curves are tuned in AsusSMC itself: the app and helper copy the curve AsusSMC reports for the chosen mode (FC0R-FC2R, FG0R-FG2R) to FCST/FGST unchanged, on every AsusSMC version; the app has no curve logic of its own (FR-AS9). Only the keys `ASCL`, `FCST` and `FGST` are whitelisted, and values are checked against the kext's own rules.
- `APGLaunchHelper/` — login-item helper embedded in `AMD Power Gadget.app/Contents/Library/LoginItems/`
- `MacKernelSDK/` — git submodule (Acidanthera)

## Build

```bash
./Scripts/build.sh              # deps + all 4 schemes + flatten + zip + summary
./Scripts/build.sh --clean      # full rebuild (what CI runs)
```

- Output: `build/Release/` and `build/Release.zip`; full xcodebuild log at `build/build.log`
- Useful flags: `--configuration Debug`, `--arch x86_64`, `--skip-deps`, `--no-zip`, `--verbose`, `--vsmc-ref <ref>`
- Dependencies (Lilu.kext, VirtualSMC, MacKernelSDK submodule) are prepared automatically. They are pinned: Lilu 1.7.2 (SHA-256) and VirtualSMC 1.3.8 (commit), set in `build.sh`. Prebuilt kexts may be placed in `../sdk/` (outside the repo) to avoid network downloads; the script symlinks them in.
- Build order matters: APGLaunchHelper must build before AMD Power Gadget (its CopyFiles phase embeds the helper). `build.sh` already handles this — don't build schemes out of order.
- **Version**: single source of truth is `AMDRYZEN_KEXT_VERSION` in `SMCAMDProcessor.xcodeproj/project.pbxproj` (currently 0.7.6). Never bump `CURRENT_PROJECT_VERSION`/`MARKETING_VERSION` individually.

CI (`.github/workflows/main.yml`, `macos-26-intel`) runs `./Scripts/build.sh --clean` and uploads `build/Release.zip`.
- It runs on pushes to master and tags, on PRs, and by manual dispatch.
- The build job has a read-only token; a separate job uploads releases.
- GitHub Actions must be enabled in the fork's Actions tab, or nothing runs.

## Conventions & kernel-safety rules

- **English only** in all code, comments, docs, and user-facing strings (codebase was fully translated — do not reintroduce Chinese).
- Comments carry task/issue tags like `// 0.7.6 (T8 / O26):` — preserve these prefixes when editing.
- Never call `IOLog` inside the interrupts-disabled all-core barrier (deadlock); report via flags and log outside the barrier.
- Any value coming from userspace (buffer sizes, scalar inputs, indices) must be bounds/NULL-checked before use — several CVE-class fixes (O31 family) exist; follow the validation pattern in `AMDRyzenCPUPMUserClient.cpp`.
- Per-CPU arrays are fixed-length `XNU_MAX_CPU (64)`; clamp/skip out-of-range `cpu_number()` values.
- Wrap-around/divide-by-zero guards for RAPL energy math live in `updatePackageEnergy()`; external values intentionally unchanged (decision Q1=b) — corrected values only logged under `-amdpdbg`.
- Boot debug flags: `-amdpdbg` (verbose PM/power dual-value logging), `-amdpnopchk` (skip root check for PState editing).
- `pmAMDRyzen.c/h` are C (compiled as C) — keep ABI-safe `int` returns for `extern "C"` symbols. Helpers defined in the header must be `static inline`.
- P-state definition MSRs (0xC0010064+) exist per CPU: always write them on every CPU via a rendezvous, never on one core (FR-K13). The app's table is read on CPU 0.
- Hardware-changing user-client selectors require `hasPrivilege()` (FR-U3). `writePstate()` validates against the first firmware snapshot (FR-K11): reserved bits, DfsId and VID range.
- Review fixes use `// 0.7.6 (FR-xx):` tags (K kext, U user client, S Super I/O, P SMC plugin, A app, H helper, B build, AS ASUS); the index is in `docs/Task/Active/FULL_REVIEW_FIX_AND_ASUS_PLAN.md`.
- No telemetry: the app must not send system data anywhere.
- No Xcode on the dev machine? Compile-check kext sources with `clang -fsyntax-only -mkernel` against the MacKernelSDK, Lilu and VirtualSMC headers, and Swift with `swiftc -typecheck`.

## Docs

- `docs/Task/README.md` — task index (Active / Archive with status)
- `docs/Task/Active/` — in-progress plans (PM path optimization, wake P-state restore)
- `docs/Task/Archive/YYYY-MM/` — completed plans and root-cause analyses
- `docs/incidents/` — kernel panic records (incl. a checked-in 0.7.4 kext for symbolication)
- New work: add a plan doc under `docs/Task/Active/`, update the index, move to `Archive/` when done.

## Environment notes

- **Target/test machine**: ASUS ROG Zephyrus G14 2022 hackintosh (SMBIOS `MacPro7,1`) — AMD Ryzen 9 6900HS (Rembrandt, Zen 3+, family 0x19 model 0x44, 8C/16T) + 24 GB RAM + Radeon RX 6700S (Navi 22, `0x73ff`, drives the display; RDNA2 iGPU unsupported). Runs macOS 26.4 (Darwin 25.4.0) with boot args `debug=0x44 -amfipassbeta`, SIP `0x803`. The machine currently runs **upstream `AMDRyzenCPUPowerManagement.kext` 0.7.2 (the March-2024 release, built with the macOS 12.3 SDK), not a build from this fork** — the fork's 0.7.4–0.7.6 sleep-path and bounds fixes are not deployed, and on-hardware validation is still pending. AsusSMC 1.4.3-wmifix3 is loaded (fan curve keys present; 1.4.4-wmifix4 is the next update). F0Ac/F1Ac are raw ACPI TACH values up to 1.4.3 (rpm = 2156250 / value) and real rpm from 1.4.4; the app converts by patch number (`AsusSMC.rpm(fromKeyValue:)`). ASCL also reads boot-argument and battery-toggle limits from 1.4.4. The firmware P-state table is P0 3300 / P1 2640 (firmware ships it disabled) / P2 1600 MHz. Boot EFI is the internal `disk0s1` (`/Volumes/SYSTEM` after `sudo diskutil mount disk0s1`); the USB installer's EFI is a mirror copy. Note `kextstat`/`kmutil showloaded` error out on this OS and IORegistry does not expose `CFBundleVersion` — read the kext's `Info.plist` on the EFI to confirm what is deployed. **The incident records in `docs/incidents/` are NOT from this machine** — they were captured on a MOREFINE S500 mini-PC (SMBIOS `Macmini8,1`, 16-core Ryzen, macOS 26.6.2, Lexar NM610PRO 2TB NVMe); the wake P-state plan additionally references a Ryzen 9 5900HX. Treat their root-cause conclusions as hardware-specific. It is a laptop: laptop EC fan control — do not assume desktop SMC chip behavior (NCT/ITE) applies.
- Deployment targets: kexts 10.13/10.15, apps 11.3; Swift 5; bundle IDs `wtf.spinach.*`
- Building requires macOS + Xcode (`xcodebuild`); kexts are x86_64 AMD Zen only
- Do not run the kexts on a system that matters; test on a Hackintosh with EFI backup
