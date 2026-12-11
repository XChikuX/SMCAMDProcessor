# CLAUDE.md

Fork (XChikuX, via htmambo) of [trulyspinach/SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor): XNU kernel extension for AMD Zen power management/monitoring on macOS (Hackintosh), plus a VirtualSMC sensor plugin and a monitoring app.

## Components (4 build targets)

- `AMDRyzenCPUPowerManagement/` — main kext (C/C++, kernel-side PM, MSR access, idle callback)
- `SMCAMDProcessor/` — VirtualSMC plugin kext that publishes sensor keys (requires the main kext loaded first)
- `AMD Power Gadget/` — SwiftUI monitoring app for macOS 26 (PState editor, fan control, graphs), hosted from AppKit (FR-A12):
  - Main window: `PowerToolViewController` (an `NSHostingController` built in code) hosts `PowerToolView`. Live cards for cores, frequency, temperature, power and fans; a floating Liquid Glass speed bar (Auto, speed steps, Boost); a settings inspector. State and sampling live in `PowerToolModel` (`@Observable`).
  - The graphs (`MetricCharts.swift`) animate like the original GraphView: the x axis glides (30 samples, stretched until the history fills), the y range eases over 0.9 s with no overshoot (it snaps to whole grid steps, so it moves only when the data crosses a grid line; the old spring was dropped as too bouncy), and the striped core bars glide to each reading. For speed the moving parts (lines, area, markers, stripes) are Core Animation shape layers (`ChartLayerView`), not SwiftUI: one shared 30 fps display link (`ChartClock`) computes each frame from `Motion` and sets their paths, and stops when everything has settled or the window is hidden. The still parts (grid, labels, wells, speed-step rules) are `Equatable` SwiftUI Canvases. Do not move the moving parts back into SwiftUI animations or a per-frame Canvas: that re-runs the view graph, layout and the window's whole render every frame (about 12 ms of CPU per frame; the window used a full core). Readings are averaged over each second, and core bars are smoothed. The Temperature card also draws the discrete GPU (FR-A13), read once a second from the graphics driver's IORegistry statistics (`IOAccelerator` `PerformanceStatistics`, `Temperature(C)`; no root, no SMC key); the GPU line is added only when a driver reports one, and stops while the dGPU is off. Each GPU macOS shows gets its own line, its own reading in the card header and its own inspector row (FR-A14, `GPU` in `PowerToolModel.swift`): PCI display devices, classed integrated or discrete by their PCI `compatible` IDs (AMD APUs Raven to Phoenix; `device-id` cannot be used, because AMDRadeonRembrandtHook reports the Rembrandt iGPU as 73FF, like the injected Navi 22 id), labelled GPU when alone and iGPU/dGPU when both are present. Both can run at once once that kext works, so nothing assumes a single GPU. The list is read again every 10 s, so a GPU that appears later (Eco off, the iGPU kext) gets its line. AsusSMC 1.4.5's F0Ac/F1Ac were seen frozen at their boot value, so the fan card flags readings that have not changed for a minute. Each card is its own view that reads only its own model properties. Observed properties are written only when they change. Sampling runs at 4 Hz while the window is visible and 1 Hz while it is hidden.
  - `Theme.swift` holds the palette, backdrop and card surface, and the System/Light/Dark choice (`AppAppearance`, UserDefaults `appearance`, applied to `NSApp.appearance`). The pastel is kept subtle: neutral grey in dark mode, warm off-white in light mode, with colour only in the data, the card titles and selected controls. Title bars are transparent and the window backdrop runs under them (`pastelWindowBackground()`; SMC Fans sets the same colour on its window), so every window is one colour.
  - `PStateEditorView` is a sheet; `ASUS/AsusControlsView` is hosted by `AsusControlViewController`.
  - `Main.storyboard` keeps only the main menu and the SMC Fans scenes.
  - Entry point is `main.swift` (no `@NSApplicationMain`); it also handles the elevated `--apg-asussmc-write` re-launch.
- `AMD Power Gadget/ASUS/` — AsusSMC integration (separate kext, not in this repo): AppleSMC key access (`ASCL`, `F0Ac/F1Ac`, `FC0R-FC2R/FCST`, `FG0R-FG2R/FGST`) and the ASUS Controls window. Curve read keys are ordered Balanced, Silent, Turbo. Writes need root: they go through the root helper (`Privileged/PrivilegedHelper.swift`, installed once with an admin prompt, handles `ASMC`, `FAN`, `PSTATE`, `ENABLEPSTATE`, `PPM`, `LPM`), and fall back to an admin prompt per write. Core Performance Boost always uses a per-write admin prompt. The app reuses any installed helper whose PING reports the current `PrivilegedHelper.protocolVersion`: bump it whenever helper-side behaviour changes (commands, `AsusFanPolicy`, the fan keeper), or the installed helper keeps running the old code (FR-H3). Fan curves are tuned in AsusSMC itself: the app and helper copy the curve AsusSMC reports for the chosen mode (FC0R-FC2R, FG0R-FG2R) to FCST/FGST unchanged, on every AsusSMC version; the app has no curve logic of its own (FR-AS9). Only the keys `ASCL`, `FCST`, `FGST` and `GPUC` are whitelisted, and values are checked against the kext's own rules. GPU Mode (FR-AS10, AsusSMC 1.4.6/1.4.7): three big buttons named after Armoury Crate's modes, each with an SF Symbol on a gradient badge (no ASUS artwork) and no explanatory text (the user's choice). The highlight springs between them, the active symbol bounces, and a button dips while pressed. The section shows whenever AsusSMC has the GPU keys; no boot argument is needed. The kext reads the MUX only during a request, so when it has not read it since boot the app asks for a check (`GPUC` 2, switches nothing) once per launch, through an already installed helper only (`PrivilegedHelper.sendIfRunning`, never a prompt); until then no mode is highlighted. Ultimate and Hybrid show the MUX, read from `GPUS` (or the `GMUX` key if a boot argument published it); there is no MUX write, because Hybrid blacks out the internal panel under macOS and only Windows can switch it back. Eco is the dGPU power switch: `GPUC` 0 off / 1 on / 2 check, root only, progress and result in `GPUS`. The kext refuses "off" unless the MUX is hybrid and no graphics driver is on the dGPU; the app asks for confirmation first and warns about NootRX at the next boot. Helper protocol 3 added `GPUC`.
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
- **Version**: single source of truth is `AMDRYZEN_KEXT_VERSION` in `SMCAMDProcessor.xcodeproj/project.pbxproj` (currently 0.7.7). Never bump `CURRENT_PROJECT_VERSION`/`MARKETING_VERSION` individually.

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

- **Target/test machine**: ASUS ROG Zephyrus G14 2022 hackintosh (SMBIOS `MacPro7,1`) — AMD Ryzen 9 6900HS (Rembrandt, Zen 3+, family 0x19 model 0x44, 8C/16T) + 24 GB RAM + Radeon RX 6700S (Navi 22, `0x73ff`, drives the display; RDNA2 iGPU unsupported). Runs macOS 26.7 with boot args `debug=0x44 -amfipassbeta -itlwmhe -itlwmbf asussmccharge=60 itlkick=4000` (undashed `asussmccharge=60` sets the battery charge limit, verified working), SIP `0x803`. The machine runs **this fork's kexts**: `AMDRyzenCPUPowerManagement` 0.7.7 + `SMCAMDProcessor` 1.0.1 (deployed to the EFI 2026-12-09, verified loaded via IORegistry). AsusSMC 1.4.5-wmifix5 is on the EFI and active (`AsusSMC-Patch=wmifix5` in IORegistry). F0Ac/F1Ac are raw ACPI TACH values up to 1.4.3 (rpm = 2156250 / value) and real rpm from 1.4.4; the app converts by patch number (`AsusSMC.rpm(fromKeyValue:)`). ASCL also reads boot-argument and battery-toggle limits from 1.4.4. The firmware P-state table is P0 3300 / P1 2640 (firmware ships it disabled) / P2 1600 MHz. Boot EFI is the internal FAT32 volume `SYSTEM`, currently `disk1s1` (`/Volumes/SYSTEM` after `sudo diskutil mount disk1s1`; disk numbers shift when drives change, so check `diskutil list`); the USB installer's EFI is a mirror copy. Note `kextstat`/`kmutil showloaded` error out on this OS and IORegistry does not expose `CFBundleVersion` — read the kext's `Info.plist` on the EFI to confirm what is deployed. **The incident records in `docs/incidents/` are NOT from this machine** — they were captured on a MOREFINE S500 mini-PC (SMBIOS `Macmini8,1`, 16-core Ryzen, macOS 26.6.2, Lexar NM610PRO 2TB NVMe); the wake P-state plan additionally references a Ryzen 9 5900HX. Treat their root-cause conclusions as hardware-specific. It is a laptop: laptop EC fan control — do not assume desktop SMC chip behavior (NCT/ITE) applies.
- **USB keyboard lag (BIOS 319 regression, GA402RJ)**: on BIOS 319 the xHCI controllers take one interrupt per 2.048 s (single-message MSI, interrupter 0 only), so USB keyboards lag/repeat without a kick. `ItlXhciKick.kext` + boot-arg `itlkick=4000` are load-bearing — never remove them from `config.plist`/EFI. Root cause, planned permanent fix (Option B′, MSI-X) and diagnostics scripts (`tools/irqrate.py`, `tools/typing_test.sh`) are documented in `GA402RJ-handoff-v4.md`.
- **Xcode is not on the internal disk**: it lives on the external volume `/Volumes/Xcode/Applications/Xcode.app` (26.5), which unmounts/reconnects flakily (device IDs shift; find by mount point). `xcode-select` resets to the CLT after every reboot — always build with `DEVELOPER_DIR=/Volumes/Xcode/Applications/Xcode.app/Contents/Developer ./Scripts/build.sh ...`. Always pass `--clean`: a non-clean run fails with "Stale build product" and deletes `build/Release` before dying.
- macOS 26 removed `spctl --add` (and `spctl --assess` reports "rejected"/internal errors for adhoc local builds — not meaningful). To run a locally built app, just strip quarantine: `xattr -dr com.apple.quarantine <app>`.
- Edit `config.plist` with PlistBuddy colon paths (`/usr/libexec/PlistBuddy -c "Print :NVRAM:Add:7C436110-...:boot-args"`) — `plutil` keypaths split on dots. Backups of each past config change live next to it (`config.plist.bak-pre-*`).
- Deployment targets: kexts 10.13/10.15, app and APGLaunchHelper 26.0 (FR-A12: Liquid Glass, no fallback code); Swift 5; bundle IDs `wtf.spinach.*`
- Building requires macOS + Xcode (`xcodebuild`); kexts are x86_64 AMD Zen only
- Do not run the kexts on a system that matters; test on a Hackintosh with EFI backup
