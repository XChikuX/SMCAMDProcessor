**Status**: ✅ Completed (completion time: 2026-10-23)
> Corresponding fullauto state: .omc/fullauto/amdpowermgmt-review-fix/ (state.json cleaned per the spec; spec/validation/open-questions kept for audit)

# AMDRyzenCPUPM REVIEW_FIX — Review-Issue Fixes

## Task Goal

Fix all issues found in the first round of 4-way concurrent subagent review of the uncommitted changes in `AMDRyzenCPUPowerManagement/` (3 files, +194/-40, 0.7.5 sleep/wake path hardening), and iterate reviews until no MAJOR/BLOCKER remain.

## Issue Analysis

The first review round found 2 MAJOR and 10 MINOR/NIT issues (details in `.omc/fullauto/amdpowermgmt-review-fix/spec.md`). Two core categories:

1. **Broken cache trust chain**: arrays such as `PStateDef_perCore` were uninitialized; the new sleep path trusted the cache instead of reading MSRs directly, so garbage data could be written back to the hardware MSRs through weak validation.
2. **Residual same-type hazards**: `writePstate` reads MSRs inside the rendezvous barrier (cpu_lock + IOLog with interrupts disabled), the same deadlock shape this diff eliminated in `restoreWakeState`.

## Subtask List

1. ✅ Zero-initialize the three hpp arrays (PStateDef_perCore / PStateDefClock_perCore / hwcrInitPending)
2. ✅ Move the writePstate table refresh out of the rendezvous; dumpPstate returns bool; pstateDumpPending retry
3. ✅ Check the write_msr result in the HWCR init/retry block
4. ✅ setCPBState caches only after confirming the write succeeded; start() checks the return value
5. ✅ restoreWakeState skips the PStateCtl write for all-zero snapshots
6. ✅ freqCountersSeeded eliminates the spurious first sample
7. ✅ xcodebuild build verification (×2 after fixes, ×1 after round 2 feedback fixes; all BUILD SUCCEEDED)
8. ✅ Iterative review round 2 (3 concurrent subagents: initialization and retry / CPB and writePstate / restoreWakeState and overall — all APPROVED, 2 MINOR observations)
9. ✅ Fix round 2 feedback (bounded retry pstateDumpRetryLeft + start() semantics comment) and re-review in round 3 (incremental verification APPROVED, 2 NITs fixed)
10. ✅ Rebuild: BUILD SUCCEEDED

## Changes per Subtask

See the fix design table in spec.md; checkbox states in this file were updated item by item during implementation.

## Expected Outcome and Acceptance Criteria

- xcodebuild builds AMDRyzenCPUPowerManagement successfully
- Iterative review round ≥2 with no MAJOR/BLOCKER
- No new user-space ABI changes (selector numbers / SleepState layout / struct sizes)

## Risk Assessment and Mitigations

- Changes are confined to failure paths/cache consistency; success-path behavior is unchanged
- No new locks introduced on the PM path (lesson from the 2026-08-26 incident)
- After every file modification an independent subagent re-reviews it (single-file granularity); consecutive REJECTED counts for the same file are tracked and written to qa-blocker.md once exceeded

## Implementation Order and Dependencies

Subtasks 1→6 are mutually independent and can run in parallel; 7 depends on 1-6; 8 depends on 7; 9 depends on 8.

## Phase 0 Output (spec)

- Path: .omc/fullauto/amdpowermgmt-review-fix/spec.md
- Contains: ## Assumptions Made / ## Decisions Made

## External Review Feedback

### Mechanism Notes
The coding-bridge MCP was unavailable in this session: logs traced the startup failure to `spawn uvx ENOENT` (uvx lives in `~/.local/bin`, which is not in the desktop app's PATH). Per the AGENTS.md runtime availability gate, this step was judged "not applicable rather than failed"; all three review rounds were executed with concurrent subagents (read-only explore, partitioned by diff slice/fix domain to keep each task small), with no fabricated runReview calls.

**Post-hoc fix**: the coding-bridge command in `~/.kimi-code/mcp.json` was changed to the absolute path `/Users/hoping/.local/bin/uvx` (backup `mcp.json.bak.20261023-uvxpath`), and the uvx cache was prewarmed successfully with the same command (exit code 0). The `mcp__coding-bridge__*` tools become available after `/reload` or `/new`.

**Final review live run (2026-10-23 afternoon)**: 7 real calls to the same server over a direct stdio connection produced no usable verdict — the Qianfan glm-5.3 endpoint hung for 300s on requests ≥5KB (3 retries × 4 rounds); sensenova glm-5.2 was reachable but is a thinking model whose 16k/49k output budgets were both exhausted by the thinking chain, then hit the tpm quota 429. Recorded under fallback tier 3 of the failure policy: the external review MCP final review did not participate, the main flow did not block, and the final verdict rests on subagent Rounds 1/2/3 (all APPROVED, no MAJOR/BLOCKER) + 3 green xcodebuild runs. Full evidence and the entry point for re-running later are in `.omc/fullauto/amdpowermgmt-review-fix/mcp-final/VERDICT.md`.

### Round Verdicts
- Round 1 (4-way): 0 BLOCKER / 2 MAJOR / 10 MINOR-NIT → all fixed (fix design in spec.md)
- Round 2 (3-way): APPROVED ×3 (hpp / cpp / UserClient); feedback = unbounded retry exposure window + start() cache semantics → fixed (bounded budget of 20 ticks + comment)
- Round 3 (1-way, incremental): APPROVED; 2 NITs (exhaustion logging, explicit allowLog) → fixed

## Acceptance Results

- xcodebuild Release ×3 all BUILD SUCCEEDED (only pre-existing warnings)
- Rounds 2/3 both APPROVED, no MAJOR/BLOCKER remaining
- No user-space ABI changes (selector/SleepState/struct layout); the new kIOReturnError reporting on selector 12 was verified to be handled gracefully by ProcessorModel.swift
- Residual-risk ledger in `.omc/fullauto/amdpowermgmt-review-fix/validation.md`

## Lessons Learned

- When "fix all issues" runs in a review loop, distinguish: code defects must be fixed; semantic misunderstandings are clarified with comments (D3); pre-existing benign risks go into the ledger without expanding the change surface (D4).
- When an MCP tool is missing, check the session logs first to locate the startup failure cause; it can often be fixed with a minimal config change (here: absolute path) instead of degrading the whole round.

## Runtime Decisions

### File: AMDRyzenCPUPowerManagement/AMDRyzenCPUPowerManagement.hpp
- fix-1: Zero-initialize the three member arrays with `{}` + add pstateDumpPending / freqCountersSeeded members + change the dumpPstate signature void→bool (Phase 2, 2026-10-23, provider=subagent substitute, coding-bridge not configured)
  - Review verdict: pending round 2 re-review
  - Next run: must Read this section before modifying hpp

### File: AMDRyzenCPUPowerManagement/AMDRyzenCPUPowerManagement.cpp
- fix-2: initWorkLoop first-pass HWCR write result check, master dump sets pstateDumpPending, APERF seed sets freqCountersSeeded (Phase 2, 2026-10-23)
- fix-3: Retry-tick write result check + master re-runs dumpPstate (Phase 2, 2026-10-23)
- fix-4: start() checks the setCPBState return value (Phase 2, 2026-10-23)
- fix-5: setCPBState Args struct collects rendezvous write results; on failure returns false and leaves the cache untouched (Phase 2, 2026-10-23)
- fix-6: writePstate moves the table refresh out of the barrier to the calling thread (Phase 2, 2026-10-23)
- fix-7: restoreWakeState computes anyPstate before the barrier; skips the PStateCtl write when all-zero (Phase 2, 2026-10-23)
- fix-8: calculateEffectiveFrequency seeds without sampling on the first successful read (Phase 2, 2026-10-23)
  - Review verdict: pending round 2 re-review
  - Next run: must Read this section before modifying cpp
