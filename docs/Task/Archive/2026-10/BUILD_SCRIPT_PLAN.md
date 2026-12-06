# BUILD_SCRIPT — One-Shot Local/CI Packaging Script

**Status**: ✅ Completed (completion time: 2026-10-28)
**Created**: 2026-10-28
**Created by**: Guonong + Claude Code
**Archive location**: `docs/Task/Archive/2026-10/BUILD_SCRIPT_PLAN.md`

## 1. Task Goal and Background

### Goal
Add a reproducible packaging script `Scripts/build.sh` that completes in one shot: "dependency preparation → build the 4 schemes → artifact cleanup → flattened staging → generate `build/Release.zip` → print an artifact version summary".

### Background (Current-State Analysis)

The project currently **has no packaging script**; the packaging logic lives entirely in the hand-written steps of `.github/workflows/main.yml`:

| Current state | Problem |
|---|---|
| `xcodebuild` called once per scheme | Local reproduction requires typing 4 commands by hand, then zipping manually |
| `zip -r build/Release.zip build/Build/Products/Release` | The archive contains the four-level redundant path `build/Build/Products/Release/` |
| `-arch x86_64 -arch ACID32` | `ACID32` is not a valid architecture (ocbuild only provides the clang32 toolchain and does not register that arch); the actual artifact is single-arch x86_64 |
| `rm -rf build/Build/Products/Release/APGLaunchHelper*` | Deletes the standalone copy, keeping only the copy embedded in `AMD Power Gadget.app/Contents/Library/LoginItems/` (an implicit build-order convention) |
| No dependency checks | A direct build necessarily fails when the local `MacKernelSDK` submodule is uninitialized or `Lilu.kext`/`VirtualSMC` are missing |

### Target Artifact Layout

After extraction, the root of `build/Release.zip` directly contains the 3 artifacts:

```
AMDRyzenCPUPowerManagement.kext/
SMCAMDProcessor.kext/
AMD Power Gadget.app/          (embeds Contents/Library/LoginItems/APGLaunchHelper.app)
```

## 2. Current-State Fact Check (Confirmed by Reading Code/Project Files)

- Project file: `SMCAMDProcessor.xcodeproj/project.pbxproj`
- The 4 targets and their products:
  - `AMDRyzenCPUPowerManagement` → `.kext`, `wtf.spinach.AMDRyzenCPUPowerManagement`, `CURRENT_PROJECT_VERSION = MARKETING_VERSION = 0.7.5`
  - `SMCAMDProcessor` → `.kext`, `wtf.spinach.SMCAMDProcessor`, `1.0.0d1` / `1.0.1`
  - `AMD Power Gadget` → `.app`, `wtf.spinach.AMD-Power-Gadget`, `MARKETING_VERSION = 1.7.2`
  - `APGLaunchHelper` → `.app`, `wtf.spinach.APGLaunchHelper`, sandbox enabled, deployment target 11.3
- **No target dependencies and no Shell Script build phases**; `AMD Power Gadget` embeds `APGLaunchHelper.app` via a CopyFiles phase (`dstPath = Contents/Library/LoginItems`), so **APGLaunchHelper must be built first**
- Header dependencies (corrected after a live run; see section 8 for details):
  - `MacKernelSDK` (git submodule) → IOKit / osfmk and other kernel headers
  - **`Lilu.kext`** → `Headers/kern_efi.hpp`, `Headers/kern_api.hpp` (hard build dependencies of the kexts)
  - The `VirtualSMC` repo → `VirtualSMCSDK/kern_vsmcapi.hpp`, `VirtualSMCSDK/AppleSmc.h`
- Signing: kexts use `CODE_SIGN_STYLE = Manual` with no team id → ad-hoc signing (verified `Signature=adhoc` in testing)

## 3. Task Breakdown and Status

| # | Subtask | Status |
|---|---|---|
| 1 | Requirement analysis + external review (requirement) | ⚠️ Completed, but the external review was unavailable (see section 9) |
| 2 | Implementation plan + external review (plan) | ⚠️ Completed, same as above |
| 3 | Write `Scripts/build.sh` | ✅ |
| 4 | External code review (code) and fix issues | ⚠️ Externally unavailable; replaced by self-review + live-run verification (see section 9) |
| 5 | Clean-environment live-run verification | ✅ |
| 6 | Idempotency verification | ✅ |
| 7 | Archive + update `docs/Task/README.md` | ✅ |

## 4. Implementation Notes

### `Scripts/build.sh` (the only new file)

**Parameters**

| Parameter | Default | Description |
|---|---|---|
| `--configuration <Release\|Debug>` | `Release` | Build configuration |
| `--arch <arch[,arch...]>` | `x86_64` | Target architectures; the invalid `ACID32` is not used |
| `--derived-data <dir>` | `build/DerivedData` | DerivedData path |
| `--out <dir>` | `build/Release` | Archive staging directory |
| `--zip <file>` | `build/Release.zip` | Zip file path |
| `--vsmc-ref <ref>` | `master` | VirtualSMC branch/tag/commit |
| `--skip-deps` | off | Skip dependency preparation |
| `--clean` | off | Clear DerivedData and the output directory before building |
| `--no-zip` | off | Produce only the staging directory |
| `--verbose` | off | Pass through the full xcodebuild log |

**Execution Flow**

1. **Preconditions**: `xcodebuild` / `git` / `ditto` / `zip` available; the project file exists
2. **Path normalization**: relative paths are uniformly resolved to absolute paths against the repo root (avoiding mis-resolved relative paths after `cd`); an `rm -rf` target guard rejects empty paths and `/`
3. **Dependency preparation**
   - `MacKernelSDK/Library/universal/libkmod.a` missing → `git submodule update --init --recursive`
   - `Lilu.kext/Contents/Resources/Headers/kern_api.hpp` missing → call the GitHub Releases API for the latest tag, download `Lilu-<tag>-DEBUG.zip` and install from it (equivalent to the official `bootstrap.sh` prebuilt mode, but **does not eval a remote script**)
   - `VirtualSMC/VirtualSMCSDK/kern_vsmcapi.hpp` missing → `git clone --depth 1 -b <ref>`; falls back to a full clone + `checkout` when `--branch` does not accept a commit SHA
4. **Build** (fixed order): `AMDRyzenCPUPowerManagement` → `APGLaunchHelper` → `AMD Power Gadget` → `SMCAMDProcessor`
   - `APGLaunchHelper` must build before `AMD Power Gadget`: the latter's CopyFiles phase picks up `APGLaunchHelper.app` from `BUILT_PRODUCTS_DIR`
   - The 4 invocations share the same `-derivedDataPath`, keeping `BUILT_PRODUCTS_DIR` consistent
   - On failure, print the last 60 lines of `build/build.log`
5. **Cleanup**: delete `*.dSYM`, `*.swiftmodule`, and the top-level standalone `APGLaunchHelper.app`
6. **Archive**: copy the 3 artifacts into staging with `ditto` (preserving bundle structure and signatures), verify the embedded helper exists, then `zip -r -X` inside staging (`COPYFILE_DISABLE=1` to prevent `__MACOSX`); the archive root is the artifacts
7. **Summary**: print the kext version / architecture / signature type / OSBundleLibraries and the app version

## 5. Acceptance Results

| Acceptance item | Criterion | Result |
|---|---|---|
| Clean-environment run returns 0 | exit code 0 | ✅ `EXIT=0` |
| Produces `build/Release.zip` | exists and non-empty | ✅ 5.7 MB / 91 files |
| Zip root contains the 3 artifacts | no redundant prefix | ✅ `AMD Power Gadget.app`, `AMDRyzenCPUPowerManagement.kext`, `SMCAMDProcessor.kext` |
| No `__MACOSX` entries | count is 0 | ✅ |
| kext is a valid x86_64 binary | `lipo -archs` | ✅ `x86_64` (`file`: Mach-O 64-bit kext bundle x86_64) |
| Embedded helper exists | `Contents/Library/LoginItems/APGLaunchHelper.app` | ✅ |
| Top-level standalone helper not in the archive | deleted | ✅ |
| Repeated runs do not re-clone | idempotent | ✅ second run printed "already ready" and did not trigger a clone |
| kext signature | ad-hoc | ✅ `Signature=adhoc` (consistent with the existing distribution form) |
| Relative path arguments | `--out/--zip` relative paths resolved correctly | ✅ artifacts land under the repo root `build/` rather than inside staging |

Measured artifact summary:

```
AMDRyzenCPUPowerManagement.kext  0.7.5 / 0.7.5  x86_64  adhoc
SMCAMDProcessor.kext             1 / 1.0.1      x86_64  adhoc
AMD Power Gadget.app             10 / 1.7.2     embeds APGLaunchHelper.app (OK)
```

## 6. Risk Assessment and Mitigations (Final)

| Risk | Mitigation |
|---|---|
| VirtualSMC `master` header changes break the build | `--vsmc-ref` accepts a branch/tag/commit; SHAs fall back to a full clone + branch checkout |
| GitHub API rate limits fail the Lilu version lookup | Clear error and hint; the step is skipped entirely when `Lilu.kext` already exists |
| First build takes long | `-jobs 1` matches CI; repeat builds after dependencies are ready are incremental and finish in seconds |
| `rm -rf` hitting the wrong target | Guard against empty paths and `/`; all target paths are normalized to absolute paths first |
| Ad-hoc signed kexts may need additional signing in some environments | The summary prints the signature type; the script does not change the signing policy (keeps the existing distribution form) |

## 7. Implementation Order

Requirement review → plan review → write the script → review/self-review + fixes → clean-environment live run → idempotency verification → archive (all completed)

## 8. Key Findings (Fact Corrections Made During Implementation)

1. **Lilu.kext is a required dependency, not optional**. `#include <Headers/kern_efi.hpp>` in `AMDRyzenCPUPowerManagement.hpp` resolves, via the `HEADER_SEARCH_PATHS` entry `${PROJECT_DIR}/Lilu.kext/Contents/Resources`, to Lilu's `Contents/Resources/Headers/kern_efi.hpp` (neither MacKernelSDK nor VirtualSMC ships this file). The first live run failed because of this, so Lilu was promoted to a mandatory dependency and the `--with-lilu` switch was removed.
2. **No eval of remote scripts**. The official `Lilu/Scripts/bootstrap.sh` installs prebuilt Lilu via `eval "$(curl ...)"`; the script instead uses the GitHub Releases API + download + extract directly — equivalent behavior without executing remote code.
3. **`-arch ACID32` confirmed invalid**: `xcodebuild -arch ACID32 -showBuildSettings` shows `ARCHS = ACID32` passed through verbatim, yet the artifact is always single-arch x86_64; the script no longer passes that argument.
4. **Version numbers are scattered**: `AMDRyzen` 0.7.5, `SMCAMDProcessor` 1.0.0d1/1.0.1 (with `CFBundleVersion` hardcoded to `1` in its `Info.plist`), `AMD Power Gadget` 1.7.2, and `latestKnownVersion = "0.7.5"` hardcoded in the app's `ProcessorModel.swift`. **Out of scope this time**; the script just prints the current state faithfully for verification at release time.

## 9. External Review Feedback

### Round 1 (requirement) — ❌ Unavailable
### Round 2 (plan) — ❌ Unavailable
### Round 3 (code) — ❌ Unavailable

**Note**: all three calls to the external review MCP (provider `coding-bridge`) returned `API HTTP 429: Token Plan Person monthly quota limit exceeded`; the fallback provider `codex` (`mcp__codex__codex`) had no tools mounted in this session and could not be called. Per priority 3 of §1.4 of the spec, local live-run verification + self-review cross-checking were used instead; **these changes were not reviewed by the external review MCP**.

Self-review fix log:
- Relative paths mis-resolved after `cd "$OUT_DIR"` → all path arguments normalized to absolute paths
- `rm -rf` targets lacked a guard → empty paths and `/` are rejected
- `curl | sed | head -1` could be misjudged as failed under `pipefail` due to SIGPIPE → fetch the whole JSON first, then parse
- `[ -n "$a" ] &&` before `ARCH_ARGS+=` caused a spurious `set -e` exit when the last iteration was empty → changed to an `if` block
- The summary misused the `*.kext` filename for the kext binary path → changed to `${bundle%.kext}`

## 10. Notes / Lessons Learned

- The repo's build chain currently depends on three external assets: MacKernelSDK (submodule), Lilu.kext (prebuilt), and VirtualSMC (source clone). None of them are in the repo; missing any one breaks the build — which is exactly why that bootstrap script exists in CI. This script turns them into explicit dependency-preparation steps.
- CI's `zip -r build/Release.zip build/Build/Products/Release` packs the full path into the archive; this script instead packages inside staging, so the archive root is the artifacts.
- Optional follow-ups (out of scope this time): replace CI's hand-written build steps with a call to this script; unify version numbers everywhere; automatically attach Release assets on `release: published`.
