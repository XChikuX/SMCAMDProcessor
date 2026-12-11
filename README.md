SMCAMDProcessor
========
[![Github release](https://img.shields.io/github/downloads/XChikuX/SMCAMDProcessor/total.svg?color=pink)](https://github.com/XChikuX/SMCAMDProcessor/releases)
![Github release](https://img.shields.io/github/repo-size/XChikuX/SMCAMDProcessor.svg?color=blue)
[![Continuous Delivery](https://github.com/XChikuX/SMCAMDProcessor/actions/workflows/main.yml/badge.svg)](https://github.com/XChikuX/SMCAMDProcessor/actions/workflows/main.yml)

Original [README](README_EN.md)  

# About
This is my fork of [trulyspinach/SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor) with some modifications. All code was ported from the community. Currently implemented:  

1. Fixed CPU temperature display in `iStat Menus` on 0.7.x and later;  
2. Added SMC key output for CPU power and GPU temperature;  
3. AMDRyzenCPUPowerManagement.kext now supports setting the boot-time CPB state and frequency definition;  
4. Restores the pre-sleep CPB state and frequency settings after waking from sleep.  

This repository (XChikuX) builds on the [htmambo](https://github.com/htmambo/SMCAMDProcessor) fork.

## What's new in 0.7.7

- **New look for macOS 26 Tahoe:** the app is rebuilt in SwiftUI with Liquid Glass controls and a calm theme with subtle pastel accents (neutral grey in dark mode, warm off-white in light mode). Use the toolbar's appearance menu to pick Light, Dark or System. The main window shows live core, frequency, temperature, power and fan graphs, with a floating speed bar (Auto, each speed step, Boost) and a settings sidebar. The P-State editor and ASUS Controls use the same style.
- **Animated graphs:** the history graphs move as in earlier versions: they stretch across the card as the first samples arrive, glide as each new sample comes in, and spring to a new range. Core bars glide between readings. Readings are averaged over each second, so the lines are smoother.
- **Lighter on the CPU:** the graphs are drawn directly instead of through Swift Charts, and the window updates once a second while hidden. In a test with simulated data, the window used about 5% of one core instead of a whole core.
- **Requires macOS 26 or later** for the app. The kexts keep their old minimum versions.

## What's new in 0.7.6

- **P-states:** the boot-time P1 step (80% of P0) is now written on every CPU, so it no longer shows as disabled after boot. P-state edits are checked against the firmware's own table before anything is written.
- **Privilege:** changing P-state, CPB, PPM or LPM, or probing the fan chip, now needs root, the `-amdpnopchk` boot argument, or your approval in a kernel dialog.
- **One window:** Power Gadget and Power Tool are combined. The CPU controls sit next to live Frequency, Temperature, Power and Fan graphs.
- **Stability:** many crash and bounds fixes across the kext, the user client, the SMC plugin and the app.
- **Fan chips:** Nuvoton NCT6683/67xx and ITE IT87 control and restore now follow Linux hwmon and LibreHardwareMonitor.
- **SMC keys:** `VC0C` is no longer published (it carried watts, not volts).
- **Privacy:** the app no longer sends your system configuration or chip ID to a remote server.
- **GPU temperature and power:** the Temperature and Power cards show each GPU next to the CPU, read from the graphics driver.
- **ASUS laptops:** with [AsusSMC](https://github.com/hieplpvip/AsusSMC) loaded, the app adds **ASUS Controls**:
  - live fan speeds;
  - battery charge limit (60 / 80 / 100%);
  - custom CPU and GPU fan curves (needs AsusSMC 1.4.3-wmifix3);
  - GPU Mode: Ultimate / Hybrid / Eco buttons. The MUX is shown read-only (it is set in Windows), and Eco switches the discrete GPU off (needs AsusSMC 1.4.7-wmifix7; refused while the panel is on the dGPU).

  Changes ask for an administrator password. A custom curve lasts until the fan mode changes (Fn+F5).

Details: [docs/Task/Active/FULL_REVIEW_FIX_AND_ASUS_PLAN.md](docs/Task/Active/FULL_REVIEW_FIX_AND_ASUS_PLAN.md).

## Boot arguments

Argument|Effect
---|---
`-amdpdbg`|Verbose power-management logging
`-amdpnopchk`|Skip the privilege check for hardware changes

## New properties in AMDRyzenCPUPowerManagement.kext:

Property|Default|Notes
---|---|---
CPBStatus|0|CPB state (0: disabled, 1: enabled)
SpeedID|1|ID value in the frequency table. To find the corresponding frequency, open `AMD Power Gadget.app` and look under the menu's `Speed` -> `Advanced Options`

## Building locally

```bash
./Scripts/build.sh
```

The script automatically prepares the dependencies (`MacKernelSDK` submodule, `Lilu.kext`, `VirtualSMC`), builds all 4 targets,
and outputs `build/Release.zip` (after extraction, its root contains `AMDRyzenCPUPowerManagement.kext`,
`SMCAMDProcessor.kext`, and `AMD Power Gadget.app`) along with a version summary of the built artifacts.

Common options: `--clean` (full rebuild), `--configuration Debug`, `--skip-deps`, `--no-zip`, `--help`.

The dependencies are pinned: Lilu 1.7.2 (verified by SHA-256) and VirtualSMC 1.3.8 (verified by commit). Building needs macOS with Xcode. CI builds on GitHub Actions (`macos-26-intel`) and uploads `build/Release.zip`.

> The kext version number is maintained centrally via `AMDRYZEN_KEXT_VERSION` in the project file; change it in that single place when bumping the version.

# Screenshots

![istatmenus](imgs/istatmenus.png)

![sensei_home](imgs/sensei_home.png)

![sensei_sensors](imgs/sensei_sensors.png)


## Notes
* I know `nothing` about macOS kernel development; my modifications to this software project are purely because I `enjoy tinkering`.

* Test on a machine with an EFI backup, not on a system that matters.

* I accept no liability for any loss or damage caused by your use of this software!

[![stats](https://github-readme-stats.vercel.app/api?username=XChikuX&theme=radical)](https://github.com/anuraghazra/github-readme-stats)
