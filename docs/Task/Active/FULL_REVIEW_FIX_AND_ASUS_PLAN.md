# Full Review Fixes (FR) + AsusSMC Controls

**Status**: 🟡 Implemented, awaiting Xcode build and on-hardware validation
**Created**: 2026-12-08
**Creator**: Claude Code
**Version**: 0.7.7 (`AMDRYZEN_KEXT_VERSION`); every change is tagged `// 0.7.6 (FR-xx):` or `// 0.7.7 (FR-xx):`

## 1. Goals and Background

A full review of every component (kext, user client, Super I/O drivers, VirtualSMC plugin, app, launch helper, build script, CI, `.gitignore`) produced a list of findings. Each one was checked against an upstream or reference source before being fixed. The references were:

- Linux kernel: `drivers/hwmon/nct6683.c`, `arch/x86/lib/cpu.c`, `drivers/hwmon/k10temp.c`
- LibreHardwareMonitor: `Nct677X.cs`, `IT87XX.cs`, `LpcIO.cs`
- coreboot `soc/amd/common/block/include/amdblocks/msr_zen.h`, for the P-state definition layout
- The Acidanthera VirtualSMC plugin pattern (`SMCSuperIO`, `SMCProcessor`)
- XNU `osfmk/i386/mp.h`, for the `i386_cpu_IPI` signature

The same round added an "ASUS Controls" UI. It covers the battery charge limit and fan curves, driven through AsusSMC.kext 1.4.2-wmifix2 and 1.4.3-wmifix3. AsusSMC is not part of this repository.

## 2. Boundaries

- No kext was deployed or loaded. The target machine still runs upstream 0.7.2 (see CLAUDE.md).
- No elevated AsusSMC write was performed during development. Only read-only probes and a refused non-root write were run on the live machine.
- `xcodebuild` is not installed on the development machine. The checks that ran instead:
  - Kext sources: `clang -fsyntax-only` against MacKernelSDK, Lilu and VirtualSMC headers.
  - Swift sources: `swiftc -typecheck`.
- External SMC values keep the Q1=b decision, with one exception: VC0C was removed (FR-P4).

## 3. Findings and Fixes

### Kext core (`AMDRyzenCPUPowerManagement.cpp/.hpp`, `pmAMDRyzen.c/.h`)

| Tag | Fix | Reference |
|---|---|---|
| FR-K1 | DisplayModel = (ExtModel << 4) \| BaseModel. Rembrandt was reported as model 08h; it is now 44h. | Linux `__x86_model()` |
| FR-K2 | The CPUID brand-string buffer is always NUL-terminated (13 words). | — |
| FR-K3 | The tctl table field is renamed `family`, and its length is derived from the table. | k10temp |
| FR-K4 | Named AMD PCI vendor constant. The root-complex device is retained and later released. SMN temperature path. | — |
| FR-K5 | Allocation and `OSDynamicCast` failures are checked; members start as NULL. | — |
| FR-K6 | `stop()` tears down both timers and the work loop. The Super I/O driver is deleted under its lock. | — |
| FR-K7 | When the instruction counter wraps or resets, the baseline is rebuilt instead of the delta freezing. | — |
| FR-K8 | Board strings get room for a terminating NUL. | — |
| FR-K9 | The `kunc_alert` log prints the resolved symbol. | — |
| FR-K10 | Bursts of user-client calls no longer pin the work loop at its 50 ms floor. | — |
| FR-K11 | Before any P-state write, the table is checked against a firmware snapshot taken once (reserved bits, DfsId, VID range). `writePstate()` returns `kIOReturnBadArgument`, `kIOReturnNotReady` or `kIOReturnIOError`. | coreboot `msr_zen.h` |
| FR-K12 | The header helpers are `static inline` (C99 `inline` emits no external definition). The `i386_cpu_IPI` cast matches XNU. | C99 6.7.4, XNU `mp.h` |
| FR-K13 | The boot-time P1 rewrite (80% of P0, enabled) wrote only the CPU running `start()`, while the P-state definition MSRs exist per CPU. The table the app shows is read on CPU 0, so on the G14 the 2640 MHz step appeared disabled after every boot. P1 is now written on every CPU in one rendezvous; failures are counted and logged after it. The FID is computed in exact integers: upstream 0.7.2 divided first, giving 2560 MHz on a 6900HS. On the G14 the result is `0x8000000044aaca84`, the same value the user set by hand. | ZenStates-Linux `writemsr()` (writes all CPUs); this kext's `writePstate()` and wake restore |
| FR-S5 | The LPC Super I/O probe runs once per boot. On a laptop it can reach the EC. | — |

### User client (`AMDRyzenCPUPMUserClient.cpp`)

| Tag | Fix |
|---|---|
| FR-U1 | NULL provider and NULL argument guards (`stop()` clears `fProvider`). |
| FR-U2 | The privilege alert is shown once and then cleared, whichever button is pressed. |
| FR-U3 | Every selector that changes hardware state now needs privilege: P-state (10), CPB (12), PPM/LPM, and the one-time fan probe (90). |
| FR-U4 | A PStateCtl index above 7 is rejected instead of truncated. |
| FR-U5 | The EFI board-string lookup retries a bounded number of times. |
| FR-U6 | An unknown selector returns an error. |
| FR-U7 | Super I/O selectors are serialized under one lock. |
| FR-U8 | The dead `multiply_two_numbers()` was removed. |
| FR-U9 | Fan index and PWM values are compared in 64 bits at the boundary (no truncation bypass). |

### Super I/O drivers

| Tag | Fix | Reference |
|---|---|---|
| FR-S1 | `ISSuperIOSMCFamily` is an abstract interface with a virtual destructor. | — |
| FR-S2 | NCT6683/6686/6687 changes: <ul><li>use EC port 1 at base + 4;</li><li>8 PWM outputs;</li><li>read the mode bitmask at 0xA00;</li><li>REQ/DONE override sequence;</li><li>restore only the outputs that were overridden;</li><li>reject an unconfigured base.</li></ul> | Linux `nct6683.c`, LHM `Nct677X.cs` |
| FR-S3 | NCT67xx changes: <ul><li>per-chip register tables (610X, 677xF, 6797);</li><li>control count separate from fan count;</li><li>abort on a failed address check;</li><li>read the PWM output register;</li><li>save and restore mode and command.</li></ul> | LHM `Nct677X.cs` |
| FR-S4 | IT87 changes: <ul><li>PWM_CTRL bit 7 means auto mode;</li><li>duty comes from the EXT register;</li><li>IT8665E PWM register table;</li><li>main-control bits only for fans 0–2;</li><li>LHM save/override/restore;</li><li>address validation;</li><li>`it87Exit()`.</li></ul> | LHM `IT87XX.cs`, `LpcIO.cs` |

### VirtualSMC plugin (`SMCAMDProcessor.cpp/.hpp`)

| Tag | Fix |
|---|---|
| FR-P1 | The notification handler is registered after the keys are added and sorted, and is NULL-checked. |
| FR-P2 | The core-key loop uses `<` and is capped at `MaxIndexCount`. |
| FR-P3 | Fixed the PC0c key typo. |
| FR-P4 | VC0C is no longer published: it carried watts as volts. |
| FR-P5 | `free()` and `stop()` chain to IOService. A failed start cleans up. The notifier is removed. |

### App and helper

| Tag | Fix |
|---|---|
| FR-A1 | Safe decoding of version, board and string data. The IOKit service and iterator are released. |
| FR-A2 | No crashes on short or empty driver replies. A failed call returns a zero-filled array. Core and fan counts are clamped. |
| FR-A3 | The setters return `kern_return_t`, and the UI reports a refusal (`kIOReturnNotPrivileged`). |
| FR-A4 | Telemetry removed. The system configuration and chip ID are no longer POSTed to `spinach.wtf`. |
| FR-A5 | The P-state table is read once per second, not on every graph sample. |
| FR-A6 | Polling timers are invalidated when their window closes. |
| FR-A7 | P-state editor changes: <ul><li>keeps the raw MSR bits;</li><li>9-bit VID;</li><li>rejects values wider than a field;</li><li>validated import and export;</li><li>alerts for the driver's error codes.</li></ul> |
| FR-A10 | One window: the Power Gadget graphs (Frequency, Temperature, Power, and a new Fan graph) sit in a 2 × 2 grid to the right of the Power Tool controls; the separate Gadget window (`ViewController.swift` and its storyboard scenes) is gone, and every menu opens the combined window. The fan graph reads F0Ac/F1Ac on AsusSMC, or the fastest Super I/O fan once SMC Fans has found the chip (it never starts the probe itself). `GraphView` now follows size changes, its background gradient covers views taller than wide, and a series at 0 (a stopped fan) no longer adds a grid line per sample. |
| FR-A12 | The app (and APGLaunchHelper) now require macOS 26 and are rewritten in SwiftUI, hosted from AppKit. The main window, the P-State editor (a sheet) and ASUS Controls are SwiftUI; their storyboard scenes are gone, along with the forced dark appearance and the "Use Aqua Translucent" item. Liquid Glass is used only on controls: the toolbar, the inspector, and a floating speed bar with Auto, the speed steps and Boost. The look (`Theme.swift`) is calm with subtle pastel accents: neutral grey in dark mode, warm off-white in light mode, transparent title bars over the window backdrop (SMC Fans too, which no longer forces dark), with a System / Light / Dark choice. For speed, the moving parts of the graphs are Core Animation shape layers driven by one shared 30 fps display link that stops when nothing moves (the window went from a full core to about 10–15 % of one; the still parts are Equatable Canvases), each card observes only its own data, unchanged values are not re-published, `sizingOptions` is empty, and sampling drops to 1 Hz while the window is hidden. The graphs keep the original GraphView motion: the last 30 samples, the x axis stretched until the history fills, a 1 s glide to each new sample, and a spring on the y range, which now snaps to whole grid steps so it moves only when the data crosses a grid line. The striped core bars (Effective Frequency with Demand over it) glide over 0.5 s. With Reduce Motion they jump instead. Readings are averaged over each second instead of read once, core bars are smoothed and hold their peak, and the fan card flags a reading that has not changed for a minute (AsusSMC 1.4.5 was seen publishing a frozen F0Ac/F1Ac). In a simulated-data test, 30 s of live updates took about 1.6 s of CPU, down from 30 s. `ProcessorModel`, `PrivilegedHelper` (protocol 2), FR-AS9 and FR-A11 are unchanged. |
| FR-A13 | The Temperature card shows the discrete GPU next to the CPU: `PowerToolModel.readGPUTemperature()` reads `Temperature(C)` from the graphics driver's `IOAccelerator` `PerformanceStatistics` once a second (no root, no SMC key; there are no GPU temperature keys in the SMC on the G14). The GPU line and the "GPU 69 °C" note appear only when a driver reports a temperature; the line stops while the dGPU is off. |
| FR-A14 | Per-GPU detection for hybrid laptops (AMDRadeonRembrandtHook brings up the Rembrandt iGPU next to the dGPU, so both can run at once). `GPU.findAll()` lists the PCI display devices macOS shows (a GPU hidden with `disable-gpu` drops out). It classes each as integrated or discrete by its PCI `compatible` IDs, because that kext rewrites the iGPU's `device-id` to 73FF, the id injected for the Navi 22 dGPU. Each GPU gets its own temperature line (from its own `IOAccelerator`), its own reading in the Temperature card header ("iGPU 60 °C · dGPU 71 °C"), and its own inspector row ("(no driver)" when none runs it). Labels are GPU when alone, iGPU/dGPU when both are present. The list is read again every 10 s, so a GPU that appears or returns later gets its line and the labels follow. Verified live with the 6700S alone (one line, "GPU", 66 °C); the iGPU half is untested until that kext runs. |
| FR-A15 | The Power card shows each GPU next to the CPU: `Total Power(W)` from the driver's `PerformanceStatistics`, read with the temperature in one lookup (`GPU.readStats()`), one line per GPU that reports it, with a legend and a "GPU 19 W" reading in the header. It is the driver's own total, measured differently from the CPU package power, so the two are not a system total. Checked live on the G14: 8–19 W with load. |
| FR-A12 (y axis) | The graphs' y range no longer springs (it overshot and wobbled). `Motion.Curve.ease` eases it over 0.9 s with a cubic that starts gently and settles without overshoot; a new target mid-move keeps the current speed, clamped so it never passes the target. |
| FR-A12 (boost, windows) | Boost On is gold again, as in the original app (`Pastel.gold`, dark text `Pastel.onGold`). The main window, ASUS Controls and SMC Fans each open only one window: `launch()` checks the window controller, which exists from the moment the window is created, instead of `activeSelf`, which is set only after the view loads, so quick repeated clicks on the status item or menu opened extra windows. A minimised window is restored. Clicking the Dock icon with no window visible opens the main window (`applicationShouldHandleReopen`). |
| FR-A11 | On ASUS laptops running AsusSMC, "SMC Fans" (the desktop Super I/O fan window) is hidden from the app and status-bar menus, and anything that would open it opens ASUS Controls. A laptop has no Super I/O fan chip: the probe answers chip ID FF and the table stays empty. |
| FR-H1 | The launch helper quits if the app is already running. |

### Build, CI, repository

| Tag | Fix |
|---|---|
| FR-B1 | One `build/build.log` per run, with a header per scheme (each scheme used to truncate it). |
| FR-B2 | Pinned dependencies: Lilu 1.7.2 (SHA-256 verified) and VirtualSMC 1.3.8 (commit verified). |
| FR-B3 | CI permissions: the build job is `contents: read`; a separate release job gets `contents: write`. Pushes build only on master and tags. |
| FR-B4 | `.gitignore` covers only `xcuserdata/` and `*.xcuserstate`. A stray user's scheme plist was untracked. |
| FR-B5 | A failed scheme prints the compiler diagnostics themselves first (the log tail is mostly the failing command line, thousands of characters); on GitHub Actions they also become `::error` annotations, so they show on the run page. |
| FR-B6 | CI builds on `macos-26-intel`. The kexts are x86_64-only (AMD Zen hackintosh), and `macos-latest` is now Apple Silicon (arm64). |
| FR-B7 | Xcode's "Custom" build location preference (Settings > Locations > Advanced, `IDECustomBuildProductsPath`) overrides `-derivedDataPath`, so the products went elsewhere and the archive step packaged stale ones from an earlier run. Build settings given on the command line take precedence over that preference, and every product must come from the current run (Xcode touches each bundle at the end of a build, even an incremental one). |
| FR-B8 | CI actions updated to their latest majors: `actions/checkout` v7, `actions/upload-artifact` v7, `actions/download-artifact` v8. The release job now also runs on a pushed tag (it used to need the `release` event alone, and this repository had no releases and no tags, so it was skipped on every run), and it publishes the release when the tag has none, so the package is actually attached. The artifact upload fails when `build/Release.zip` is missing instead of warning. |

## 4. AsusSMC Controls (FR-AS1–AS3)

New files:
- `AMD Power Gadget/ASUS/AsusSMC.swift`
- `AMD Power Gadget/ASUS/AsusControlViewController.swift`
- `AMD Power Gadget/main.swift`

The key semantics follow the updated wmifix3 sources: `AsusSMC.hpp`, `KeyImplementations.hpp/.cpp`, `AsusSMC.cpp` (`setFanCurve`, `readFanCurve`, `addFanCurveKeys`) and `asusfan.c`.

### Detection

- AsusSMC counts as loaded when its IORegistry service exists. The version and patch come from `AsusSMC-Version` and `AsusSMC-Patch`.
- Each feature is gated on its AppleSMC key being present:
  - `ASCL` (ui8) enables the charge limit.
  - Fan curves are detected per fan:
    - CPU: `FC0R` and `FCST` (16 bytes each).
    - GPU: `FG0R` and `FGST`.
  - The kext registers a fan's curve keys only when its boot probe of that fan succeeded.

### SMC access

- The AppleSMC user client uses selector 2 with an 80-byte `SMCKeyData` buffer. The commands are read (5), write (6) and key info (9).
- The field offsets were checked on the live machine.

### Live readings

- The window refreshes once per second while it is open, and the timer is invalidated when it closes.
- It shows:
  - `TC0C` (sp78), the CPU temperature, published by SMCAMDProcessor;
  - `F0Ac` and `F1Ac` (fpe2), the CPU and GPU fan rpm.
- `F1Ac` exists only if the second fan was spinning when the kext started.
- None of these reads is a firmware call, so polling is cheap.

### Charge limit

- Valid values are 60, 80 or 100%.
- Reading `ASCL` returns the last value set (0 means none).

### Fan curves

- A curve is 8 temperatures followed by 8 duty percentages.
- `F?0R`, `F?1R` and `F?2R` read the firmware curves of **Balanced, Silent and Turbo**, in that order. This is the argument order the firmware call expects, not the thermal-policy numbering. The first version had these labeled Quiet/Balanced/Performance; that is now corrected.
- `FCST` and `FGST` write a custom curve. A custom curve:
  - carries no mode;
  - stays active until the thermal policy changes (Fn+F5 or Armoury Crate), when the EC returns to that mode's firmware curve;
  - is reported by reading the key back, which returns the last curve written (zeros if none).
- The kext refuses, and the app now checks the same:
  - an empty curve;
  - a decrease in either row;
  - a hottest point above 100 °C (the first version missed this rule);
  - a hottest point below 60%, or a duty above 100%.

### Privilege

- AppleSMC rejects writes from processes that are not root (`kIOReturnNotPrivileged`).
- When that happens, the app runs its own executable with `--apg-asussmc-write <KEY> <hex>` through `do shell script … with administrator privileges`.
- `main.swift` handles that invocation before AppKit starts:
  - it accepts only `ASCL`, `FCST` and `FGST`;
  - it validates the value, writes it and reads it back;
  - it exits 0 (ok), 1 (write failed) or 2 (bad arguments).

### UI

- "ASUS Controls…" appears in the app menu and the status bar menu, and the fan button opens it, but only when AsusSMC is loaded.
- The window has three parts:
  - the live readings line;
  - the charge-limit section;
  - the fan-curve section: CPU/GPU picker (only when both fans have curve keys), plot of the three firmware curves plus the edited one, 8×2 editor, "Load: Balanced / Silent / Turbo / Last Written", and "Apply Custom Curve".
- Sections use an Auto Layout panel instead of `NSBox`. `NSBox` positions its content view with autoresizing, so a section collapsed to its title when its content was a single label.
- When the fan-curve keys are absent:
  - with a wmifix2 build, the section explains that 1.4.3 (wmifix3) is needed;
  - with a wmifix3 build, it says the firmware probe failed.

### Verified on the live machine

The machine runs AsusSMC 1.4.2 wmifix2. All checks were non-root and read-only; none of the elevated-helper argument checks reaches a write.
- AsusSMC detected; `ASCL` = 60.
- No curve keys for either fan, as expected for wmifix2.
- Live readings: `F0Ac` about 865 rpm and `TC0C` about 68–75 °C, decoded the same as asusfan. `F1Ac` is absent (one fan was registered at boot).
- The validation messages cover each kext rule.
- The elevated helper exits 2 for:
  - an `FGST` curve at 110 °C;
  - a read-only key;
  - a short payload.
- The window was rendered offscreen, light and dark. Two variants:
  - the real state of this machine;
  - a scratch copy of `AsusSMC.swift` faking both fans' curve keys, to check the editor layout.
- The earlier checks still hold:
  - a non-root write is refused and leaves the value unchanged;
  - the AppleScript quoting survives a path containing quotes and apostrophes.

### 0.7.7 follow-up (FR-AS8)

These items came from the user's list after the first deploy. Most of them landed in `ed08df2`: the root helper (FR-H2), fan profiles (FR-AS4/AS5), the 2640 MHz step, and the scrolling ASUS window with "Apply" (FR-AS6). The audit then found two gaps, fixed here:

- **Auto curve:** Auto wrote the stock firmware curve unchanged (Balanced: 69% at 98 °C). That is what applies with Automatic Speed Adjustment on and what the helper applied at boot, so the G14 still ran the curve that hangs it at 91–94 °C. Every profile now gets the steep tail. On the G14 that gives CPU Balanced 88 °C 72%, 90 °C 84%, 92 °C 94%, 94 °C 100%.
- **Profiles follow the CPU setting:** a manual step now offers only its own profile (3300 Turbo, 2640 Balanced, 1600 Silent), with no Auto alternative. The helper applies the profile the live CPU settings call for at boot and after wake: CPB → Turbo, Automatic Speed Adjustment → Auto, otherwise the step's profile.

### Tuned curves from AsusSMC, helper versioning (FR-AS9, FR-H3)

- **FR-AS9:** the user tunes the fan curves in AsusSMC itself, which reports them in FC0R–FC2R and FG0R–FG2R. The app and helper write the curve of the chosen mode to FCST/FGST unchanged, on every AsusSMC version. The CPU setting only picks which one: 3300 Turbo, 2640 Balanced, 1600 Silent, Automatic Speed Adjustment Balanced, Core Performance Boost Turbo. The app's own steep tail (FR-AS8) is removed. A curve must still pass the kext's write rules, which the app checks before writing (8 points, never decreasing, hottest point ≤ 100 °C and ≥ 60 %). The stock Silent curves (41 % / 45 % at 98 °C) fail that rule, so Silent is refused until AsusSMC reports a tuned curve.
- **FR-H3:** the app used to treat the helper as outdated unless it was byte-for-byte the app's executable, so every rebuild asked for the administrator password again. The helper now reports `PrivilegedHelper.protocolVersion` in its PING reply, and the app keeps using any helper that speaks the current version. Bump the version only when the helper's behaviour changes. Version 2 is FR-AS9, so installing this build asks once more.

### GPU Mode (FR-AS10)

- **FR-AS10:** ASUS Controls has a GPU Mode section for AsusSMC 1.4.6 and 1.4.7. It shows three big buttons named after Armoury Crate's modes, with no explanatory text. Each has an SF Symbol on a gradient badge (no ASUS artwork): a full gauge on orange-pink for Ultimate, a half gauge on blue for Hybrid, a leaf on green for Eco. The highlight springs between them, the active symbol bounces, and a button dips while pressed (all off with Reduce Motion). The section shows whenever AsusSMC has the GPU keys, with no boot argument. `GPUS` reads the MUX only during a request, so when it has not been read since boot the app asks for a check (`GPUC` 2, switches nothing) once per launch. That goes through an already installed helper only (`sendIfRunning`, never a password prompt); until the answer arrives no mode is highlighted. A failed request raises an alert; nothing else is reported. **Ultimate** and **Hybrid** show the MUX, read-only. The MUX comes from `GPUS` once the kext has read it, else from the boot-time `GMUX` key (boot-arg `asussmcgmux=1`). AsusSMC has no MUX write on purpose: Hybrid puts the panel on the iGPU, which has no macOS driver, and only Windows can switch it back. **Eco** is the dGPU power switch through `GPUC` (0 off, 1 on, 2 check; root only, through the helper or a one-time admin prompt). Progress and the result appear in `GPUS`. The app does not offer Eco when a refusal is already known (Ultimate, or a driver on the dGPU) and asks for confirmation before "off", warning that NootRX may stop the next boot without the GPU. The kext's own guards still decide. Hybrid switches the dGPU back on from Eco. The helper's protocol version is now 3 (ASMC accepts `GPUC`, refused while a request is running; no read-back, because `GPUC` is a command).
- **Not verified:** none of the dGPU switch has run on hardware (AsusSMC README). The tiles were rendered offscreen with simulated states; the window itself was not captured (screen recording is off for the build session).

## 5. Remaining Validation (user)

1. Run `./Scripts/build.sh --clean` with Xcode installed (the pbxproj gained the ASUS group and `main.swift`; `@NSApplicationMain` was removed).
2. Deploy to the G14 with an EFI backup. Then check:
   - the main window shows the core card and four graphs, the floating speed bar and the settings inspector; the graphs follow the fans, and the window resizes down to 560 × 520 (FR-A10, FR-A12);
   - the speed bar: Auto, each step and Boost do what the old controls did (the same PPM, PSTATE and CPB commands and fan profile), and Boost still asks for the password;
   - the appearance menu switches between Light, Dark and System, and the choice survives a relaunch; the status-bar text stays readable when the app is forced Light under a dark menu bar (FR-A12);
   - Activity Monitor shows a low CPU percentage with the window open, and lower still when it is minimised or covered (FR-A12);
   - Reduce Motion, Reduce Transparency and Increase Contrast (System Settings → Accessibility → Display) still leave every window readable (FR-A12);
   - after boot, the main window lists 3300, 2640 and 1600 MHz without enabling P1 by hand, and still does after sleep (FR-K13);
   - the P-state editor still applies edits;
   - an out-of-range VID or DfsId is rejected with an alert;
   - the privilege prompts appear for CPB, PPM, LPM and P-state changes.
3. Set the charge limit to 80% from ASUS Controls (an admin prompt appears), then confirm `ASCL` reads back 80.
4. After installing AsusSMC 1.4.3-wmifix3:
   - confirm the Balanced, Silent and Turbo curves load for each fan that has keys, and match `asusfan`;
   - apply an edited curve and confirm "Last Written" matches it;
   - watch the live rpm react;
   - press Fn+F5 and confirm the EC returns to the firmware curve.
5. Desktop boards with NCT/ITE chips need a separate fan-control regression check. The G14 has no LPC Super I/O fan chip.
