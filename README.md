SMCAMDProcessor
========
[![Github release](https://img.shields.io/github/downloads/htmambo/SMCAMDProcessor/total.svg?color=pink)](https://github.com/htmambo/SMCAMDProcessor/releases)
![Github release](https://img.shields.io/github/repo-size/htmambo/SMCAMDProcessor.svg?color=blue)
[![Continuous Delivery](https://github.com/htmambo/SMCAMDProcessor/actions/workflows/main.yml/badge.svg)](https://github.com/htmambo/SMCAMDProcessor/actions/workflows/main.yml)

Original [README.md](https://github.com/htmambo/SMCAMDProcessor/blob/master/README_EN.md)  

# About
This is my fork of [trulyspinach/SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor) with some modifications. All code was ported from the community. Currently implemented:  

1. Fixed CPU temperature display in `iStat Menus` on 0.7.x and later;  
2. Added SMC key output for CPU power and GPU temperature;  
3. AMDRyzenCPUPowerManagement.kext now supports setting the boot-time CPB state and frequency definition;  
4. Restores the pre-sleep CPB state and frequency settings after waking from sleep.  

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

> The kext version number is maintained centrally via `AMDRYZEN_KEXT_VERSION` in the project file; change it in that single place when bumping the version.

# Screenshots

![istatmenus](imgs/istatmenus.png)

![sensei_home](imgs/sensei_home.png)

![sensei_sensors](imgs/sensei_sensors.png)


## Notes
* I know `nothing` about macOS kernel development; my modifications to this software project are purely because I `enjoy tinkering`.

* I accept no liability for any loss or damage caused by your use of this software!

[![stats](https://github-readme-stats.vercel.app/api?username=htmambo&theme=radical)](https://github.com/anuraghazra/github-readme-stats)
