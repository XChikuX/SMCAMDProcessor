# Task Index

## Active Tasks

- 🟡 [Full Review Fixes (FR) + AsusSMC Controls](Active/FULL_REVIEW_FIX_AND_ASUS_PLAN.md) — Implemented, awaiting build/hardware validation (2026-12-08)
  - Every finding was checked against Linux hwmon, LibreHardwareMonitor, coreboot or XNU before it was fixed:
    - Kext: K1–K13, S5. User client: U1–U9. Super I/O: S1–S4. SMC plugin: P1–P5. App and helper: A1–A7, H1. Build and CI: B1–B4.
    - Telemetry removed; VC0C no longer published; Lilu and VirtualSMC pinned.
  - New "ASUS Controls" window: live fan rpm, charge limit 60/80/100, and custom CPU/GPU fan curves (firmware Balanced, Silent and Turbo shown for reference).
    - It appears only when AsusSMC.kext is loaded. Curves need 1.4.3-wmifix3. Writes ask for an admin password.
  - **TODO**: Xcode build (only clang syntax checks and a swiftc typecheck have run), on-hardware validation (steps in the plan's §5)
- 🟡 [AMDRyzenCPUPM Wake P-state Restore Fix](Active/AMDRyzenCPUPM_WAKE_PSTATE_RESTORE_FIX_PLAN.md) — In progress (2026-11-17)
  - Sink wake restore into work loop, write and read-back verification, bounded retries, retain last-known-good table, plus App non-contiguous level display and real index mapping
- 🟡 [AMDRyzenCPUPM 076_PM_PATH_OPTIMIZATION — kext 0.7.6 PM path optimization plan](Active/AMDRyzenCPUPM_076_PM_PATH_OPTIMIZATION_PLAN.md) — In progress (2026-10-29)
  - Main line: eliminate MSR accesses in interrupts-disabled context (idle callback + all-core barrier), sink wake restore into work loop, fix two user-space-triggerable kernel panic paths, `pmRyzen_stop()` infinite loop and power conversion errors
  - Audit found 33 issues (2 HIGH / 1 BLOCKER / 10 MAJOR / 7 MEDIUM / 9 MINOR / 2 LOW / 2 NIT); Round 1 verification PARTIAL (1 false positive corrected + 8 wording fixes, 11 new items), Round 2 verification CONDITIONAL (F1/F2/F3 fixed, plus 2 pre-existing MAJOR found), Round 3 verification CONDITIONAL (M1/M2/M3 fixed, plus sector-index-family out-of-bounds found)
  - **First batch completed and committed** (`91aa480`): T9 (symbol validation / null-pointer guards / cleanup / panic downgrade), T7 (infinite loop), T13 (user-space output buffer validation), O4 (bounded HWCR retry), O23 (moved IOLog out of the barrier) + Round 3's M1/M2/M3 → version 0.7.6, Release build passes
  - **Second batch (T8) completed**: O12 (RAPL conversion, external values unchanged per Q1=b, dual-value comparison under `-amdpdbg`), O24 (rebuild energy baseline on sleep/wake), O13 (DfsId mask), O26 (guard added to boot-time P1 definition rewrite, rewrite kept per Q2=a)
  - **Upstream merge completed** (`4c442e7`): single source of truth for the version number (only change `AMDRYZEN_KEXT_VERSION` in one place)
  - **Build script fix completed** (`fda899b`): `Scripts/build.sh` no longer force-downloads Lilu / clones VirtualSMC over the network when the local `../sdk` symlink is missing; `./Scripts/build.sh --clean` exits 0 locally and produces `build/Release.zip`
  - **TODO**: T1~T6 main line (depends on T0: XNU source not reachable locally), T10 (lock-free ring buffer), T11; deployment and 72h field verification to be performed by the user on the Hackintosh (steps in plan doc §5.1 / §5.2)

## Completed Tasks (Archive)

### 2026-10
- ✅ [CI_VERSION_SYNC — CI switched to packaging script + single-source version number](Archive/2026-10/CI_VERSION_SYNC_PLAN.md) — Completed 2026-10-28
- ✅ [BUILD_SCRIPT — one-click packaging script for local/CI](Archive/2026-10/BUILD_SCRIPT_PLAN.md) — Completed 2026-10-28
- ✅ [AMDRyzenCPUPM REVIEW_FIX — fixes for issues found in review](Archive/2026-10/AMDPOWERMGMT_REVIEW_FIX_PLAN.md) — Completed 2026-10-23


### 2026-08
- ✅ [AMDRyzenCPUPM 0.7.2 Spinlock Panic — 0.7.4 fix record](Archive/2026-08/AMDRyzenCPUPM_072_SPINLOCK_FIX_PLAN.md) — Completed 2026-08-26
- ✅ [AMDRyzenCPUPM SLEEP_RDMSR root cause analysis](Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_ROOTCAUSE.md) — Completed 2026-08-31
- ✅ [AMDRyzenCPUPM SLEEP_RDMSR_FIX implementation](Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md) — Completed 2026-08-31
- ✅ [AMDRyzenCPUPM NVMe Panic sync record](Archive/2026-08/AMDRyzenCPUPM_NVME_PANIC_RECORD.md) — Completed 2026-08-31
