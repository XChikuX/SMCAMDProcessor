# CI_VERSION_SYNC — CI Switches to the Packaging Script + Single Source of Truth for Versions

**Status**: ✅ Completed (completion time: 2026-10-28)
**Created**: 2026-10-28
**Created by**: Guonong + Claude Code
**Archive location**: `docs/Task/Archive/2026-10/CI_VERSION_SYNC_PLAN.md`

## 1. Goal and Background

Building on `BUILD_SCRIPT` (`Scripts/build.sh` implemented and verified), this task does two things:

1. **CI switches to the unified script**: the 4 hand-written `xcodebuild` + `zip` steps in `.github/workflows/main.yml` are replaced by a call to `Scripts/build.sh`, eliminating the fork of "local script vs. CI as two separate packaging codepaths", and incidentally removing the invalid `-arch ACID32`, fixing the four-level redundant path inside the archive, and making the Release page attach assets automatically.
2. **Single source of truth for versions**: eliminate the current situation where the 4 components' version numbers are each maintained separately and some are hardcoded in source.

### Current Version Number Facts

| Location | Before change | Problem |
|---|---|---|
| pbxproj `AMDRyzenCPUPowerManagement` target | `CURRENT_PROJECT_VERSION = MARKETING_VERSION = 0.7.5` | duplicated with the hardcoded value inside the app |
| pbxproj `SMCAMDProcessor` target | `CURRENT_PROJECT_VERSION = 1.0.0d1`, `MARKETING_VERSION = 1.0.1`, `MODULE_VERSION = 1.0.0d1` | the three values disagree with each other |
| `SMCAMDProcessor/Info.plist` | `CFBundleVersion = 1` (hardcoded) | decoupled from the target settings |
| pbxproj `AMD Power Gadget` target | `MARKETING_VERSION = 1.7.2`, `CURRENT_PROJECT_VERSION = 10` | kept unchanged (marketing number + build number, per convention) |
| pbxproj `APGLaunchHelper` target | `1` / `1.0` | consistent, left as-is |
| `AMD Power Gadget/ProcessorModel.swift` | `latestKnownVersion = "0.7.5"` hardcoded | the source must be edited on every kext version bump |

> The number `0.7.5` must appear **simultaneously** in the kext's `CFBundleVersion` / `CFBundleShortVersionString` / `MODULE_VERSION` (what the app reads through the user client is `MODULE_VERSION`); any drift breaks the app's version comparison behavior.

## 2. Actual Changes

### 1. `.github/workflows/main.yml`

- Removed the `PROJECT_TYPE` / `ACID32` / `JOB_TYPE` environment variables and the manual ocbuild / Lilu bootstrap / VirtualSMC clone steps (`Scripts/build.sh` already covers these three dependency preparations: the MacKernelSDK submodule, the prebuilt Lilu.kext package, and the VirtualSMC clone)
- The build step changed to `./Scripts/build.sh --clean`
- The artifact upload path changed to `build/Release.zip`
- Added: on `release: published`, `gh release upload --clobber` attaches `build/Release.zip` to the Release page (`permissions: contents: write` + step-level `GH_TOKEN`)

### 2. Single Source of Truth for Versions

- Added `AMDRYZEN_KEXT_VERSION = 0.7.5` at **project level** in the pbxproj (`B57D27FC` Debug / `B57D27FD` Release) as the single source
- `AMDRyzenCPUPowerManagement` target: `CURRENT_PROJECT_VERSION` / `MARKETING_VERSION` changed to `"$(AMDRYZEN_KEXT_VERSION)"`; `MODULE_VERSION` stays `"$(CURRENT_PROJECT_VERSION)"`
- `SMCAMDProcessor` target: `CURRENT_PROJECT_VERSION = MARKETING_VERSION = 1.0.1`, `MODULE_VERSION = "$(CURRENT_PROJECT_VERSION)"`
- `SMCAMDProcessor/Info.plist`: `CFBundleVersion` changed from the hardcoded `1` to `$(CURRENT_PROJECT_VERSION)`
- `AMD Power Gadget/Info.plist`: added `LatestKnownAMDRyzenCPUPowerManagementVersion = $(AMDRYZEN_KEXT_VERSION)`
- `AMD Power Gadget/ProcessorModel.swift`: `latestKnownVersion` changed to read Info.plist in a closure, falling back to the hardcoded `"0.7.5"` when missing or empty

### 3. Out of Scope

- Not changing `AMD Power Gadget`'s own 1.7.2 / 10, nor `APGLaunchHelper`'s 1.0
- No changes to kext behavior logic or the signing policy

## 3. Acceptance Results

| Acceptance item | Criterion | Result |
|---|---|---|
| Project file parses | `xcodebuild -list` | ✅ 4 schemes listed normally |
| Build settings expand correctly | `xcodebuild -showBuildSettings` | ✅ AMDRyzen: `AMDRYZEN_KEXT_VERSION/CURRENT_PROJECT_VERSION/MARKETING_VERSION/MODULE_VERSION = 0.7.5`; SMCAMDProcessor: all three version numbers are `1.0.1` |
| `./Scripts/build.sh` succeeds | exit code 0 | ✅ |
| `AMDRyzenCPUPowerManagement.kext` | `CFBundleVersion = CFBundleShortVersionString = 0.7.5` | ✅ verified by reading the built Info.plist |
| Version reported by the kext to the app | `MODULE_VERSION` string in the binary | ✅ `strings` hit `0.7.5` |
| `SMCAMDProcessor.kext` | `CFBundleVersion = CFBundleShortVersionString = 1.0.1` | ✅ no longer the hardcoded `1` |
| `AMD Power Gadget.app` | Info.plist contains `LatestKnownAMDRyzenCPUPowerManagementVersion` | ✅ reads `0.7.5` |
| App version comparison logic | fallback path | ✅ falls back to `"0.7.5"` when Info.plist is missing/empty |
| workflow YAML valid | YAML parse | ✅ 4 step names correct |
| Packaging artifact structure unchanged | zip root | ✅ still the 3 artifacts |

### Two Technical Notes from Implementation

1. **`$(...)` in pbxproj must be quoted**: writing `CURRENT_PROJECT_VERSION = $(AMDRYZEN_KEXT_VERSION);` directly makes the old-style plist parser report `missing semicolon in dictionary` and the project won't open at all; after changing to `"$(AMDRYZEN_KEXT_VERSION)"` it works (the same reason Xcode itself writes `MODULE_VERSION = "$(CURRENT_PROJECT_VERSION)";`).
2. **The Info.plist injection really expands**: that key reads `0.7.5` in the built `AMD Power Gadget.app/Contents/Info.plist`, confirming build-time variable expansion takes effect.

## 4. Risks and Mitigations

| Risk | Mitigation |
|---|---|
| A pbxproj editing slip makes the project unopenable | Verify with `xcodebuild -list` + a full rebuild immediately after each change |
| Info.plist variables not expanded | Verify the built Info.plist by reading it with PlistBuddy |
| The app can't read the new key, breaking version checks | The Swift side keeps the hardcoded fallback, and empty strings fall back too |
| CI behavior change (bootstrap removed) | The script covers all three dependency preparations; the same path was verified locally in a live run |
| `gh release upload` needs a token | `permissions: contents: write` + step-level `GH_TOKEN` |
| Lilu version lookup hit by GitHub API rate limits | The step is skipped entirely when `Lilu.kext` already exists; failures raise a clear error |

## 5. External Review

Carrying over the previous task's conclusion: the external review MCP (coding-bridge) returned 429 quota exceeded and codex was not mounted → this task likewise used **local live-run verification + item-by-item checking** instead, and it is stated here explicitly that no external review took place.

## 6. Status

- Requirements/plan: ✅
- Implementation: ✅
- Verification: ✅
- Archive: ✅
