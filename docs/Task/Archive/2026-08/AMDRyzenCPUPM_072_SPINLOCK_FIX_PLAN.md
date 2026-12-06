# AMDRyzenCPUPM SLEEP_RDMSR_FIX Task Plan

> **Status**: ✅ Completed (completion time: 2026-08-31)
> **Archive location**: [`Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md`](../Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md)
> **Implemented kext version**: 0.7.5

## One-Line Summary

Remove the preemption of `cpu_lock` caused by the synchronous MSR reads in `getCPBState()` /
`dumpPstate()` on the `setPowerState(0)` path; delete the master `dumpPstate` at the end of
`restoreWakeState`; add a first-pass HWCR monitoring probe in `initWorkLoop`; bump version
0.7.4 → 0.7.5.

## Subtask Outcomes

- A. Remove read_msr from the setPowerState(0) path — ✅ (also removed the -amdpdbg-guarded IOLog)
- B. Re-verify wake-path P-state collection — ✅ (already implemented in the initWorkLoop first pass)
- C. Remove the master dumpPstate at the end of restoreWakeState — ✅
- D. Version 0.7.4 → 0.7.5 — ✅
- E. First-pass HWCR monitoring probe in initWorkLoop — ✅

## External Review Results

- Plan: APPROVED (Round 3/5, coding-bridge)
- Code: Conditionally approved (treated as APPROVED + observations, Round 2/2, coding-bridge)

## Unresolved Tech Debt

1. `restoreWakeState:805` performs read_msr inside the `mp_rendezvous` barrier — to be handled in 0.7.6
2. The lock-free setPowerState path leaves a “black-box window before the crash” — 0.7.6 will introduce a lock-free Ring Buffer

## Acceptance Window

- Passed: build, grep self-check (no read_msr / IOLog in setPowerState(0)), diff stat
- Pending user: 72h on-machine run verification (per PLAN §10 T6); notify to close the issue once it passes
