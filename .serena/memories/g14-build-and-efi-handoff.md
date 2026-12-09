# Handoff: kext & app build + deployment (G14 Hackintosh)

## Machine
- ASUS ROG Zephyrus G14 2022 (GA402RJ): Ryzen 9 6900HS (0x19/0x44), RX 6700S 0x73ff, SMBIOS MacPro7,1, macOS 26.7.3, OpenCore 1.0.8, SIP 0x803.
- OCLP root patches active (-amfipassbeta/AMFIPass.kext). Re-apply after every macOS update (updates wipe them but do NOT touch the ESP).

## Build
- Repo: /Users/gwako/Documents/SMCAMDProcessor (XChikuX fork of trulyspinach).
- `./Scripts/build.sh --skip-deps --no-zip`; clean/CI: `--clean`. Pinned deps: Lilu 1.7.2, VirtualSMC 1.3.8.
- Output build/Release/: AMDRyzenCPUPowerManagement.kext 0.7.6, SMCAMDProcessor.kext 1.0.1, AMD Power Gadget.app 1.7.2 (build 10), macOS 26.5 SDK.
- Version truth: AMDRYZEN_KEXT_VERSION in project.pbxproj. APGLaunchHelper builds before app.
- Xcode at /Volumes/Xcode/Applications/Xcode.app (not /Applications); xcode-select -> CLT, so xcrun simctl fails; use full path simctl.
- xcode-select resets to CLT after every reboot -> build with `DEVELOPER_DIR=/Volumes/Xcode/Applications/Xcode.app/Contents/Developer` (no sudo needed) instead of `sudo xcode-select -s`.
- The Xcode volume DROPS OFF during a session: it was /Volumes/Xcode = disk10s1 earlier, then vanished entirely (disk10 gone from `diskutil list`, `diskutil list external physical` empty) -> the drive is disconnected, the user must re-attach it. Always check `ls /Volumes/` + `ls /Volumes/Xcode/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild` before building. `find /Volumes -maxdepth 3 -name Xcode.app` may miss it (filesystem boundary).
- `build.sh` staleness check: an incremental run that does not relink an unchanged kext dies with "Stale build product" -> rerun with `--clean`.
- `ditto src dst/` copies the SOURCE CONTENTS into dst (dumps an inner Contents/ folder at the destination). Always copy apps as `ditto "src.app" "$DEST/name.app"`.

## EFI state (verified 2026-12-09)
- Internal ESP = /Volumes/SYSTEM (disk1s1 this boot). It is NOT always mounted -> `sudo diskutil mount disk1s1`; diskutil works only unsandboxed for the agent.
- Internal ESP disk0s1 "SYSTEM" -> /Volumes/SYSTEM; USB EFI -> /Volumes/EFI. Disk IDs shift per boot; re-run diskutil list.
- Fork kexts on both EFIs, verified via ioreg (kextstat/kmutil showloaded broken on this OS).
- AsusSMC on internal EFI: 1.4.5 (user updated 2026-12-09; folder AsusSMC-1.4.5-wmifix5 on Desktop); running system still reported "AsusSMC-Patch"=wmifix4 (1.4.4) until it reboots with the new EFI.
- CPBStatus=0 both EFIs (nesting: personality dict -> CPBStatus, merged top-level by OpenCore; repo source AMDRyzenCPUPowerManagement/Info.plist). boost OFF by default (user's explicit choice, thermal). Runtime toggle via AMD Power Gadget. Semantics: >=1 leave boost on, 0 kext disables CPB at load + re-applies on wake.
- Misc.Boot.LauncherOption: Full internal, Disabled USB (OC 1.0.8 location is Misc.Boot, NOT Misc.Security - legacy path is dead).
- boot-args: internal `debug=0x44 -amfipassbeta -itlwmhe -itlwmbf itlkick=4000`; USB same but itlkick=2500.
- Internal keeps EFI/Microsoft (Windows dual-boot). secureBootModel stays Disabled (WiFi injection). UEFI Secure Boot stays off.
- macOS updates don't touch ESP; only OCLP re-patch needed after.

## Pitfalls
- plutil splits keypaths on dots: personality "wtf.spinach.AMDRyzenCPUPowerManagement" breaks plutil paths -> use PlistBuddy colon paths.
- plutil -replace silently CREATES missing keys; verify with -extract after any scripted config edit; count LauncherOption occurrences.
- Never assume boot source; nvram boot-path may be unset.
- USB FAT CPBStatus reverted twice (suspect dirty-FAT flush): sync + clean eject + re-verify after USB boots. Internal never reverted.
- App "can't be opened" = Gatekeeper quarantine xattr, clear it.
- Simulator runtimes: only simctl runtime delete <build> (MobileAsset cryptexes).
- docs/incidents/ are from a MOREFINE S500, not this G14 - don't transfer root causes.
