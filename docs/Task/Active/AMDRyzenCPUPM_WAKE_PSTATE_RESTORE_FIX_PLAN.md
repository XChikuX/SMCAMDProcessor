# AMDRyzenCPUPM Wake P-State Restore Fix Plan

**Status**: 🔄 In progress (start time: 2026-11-17)
**Created**: 2026-11-17
**Creator**: Kimi Code

## 1. Goals and Background

After waking from long sleep, the P1 definition of the Ryzen 9 5900HX loses only the bit63 enable bit while P0/P2 remain enabled; Power Tool stops scanning at the first disabled entry and only shows P0. The current wake restore neither checks MSR write results nor reads back to verify, and the subsequent resample then overwrites the cache with the unverified hardware table.

Goals of this fix:

- After wake, restore P-states from the pre-sleep snapshot and verify the enable bit and frequency fields.
- Bound retries when restore fails; do not overwrite the last-known-good snapshot with the unverified hardware table.
- Move restore into the work loop, executed serially with periodic sampling.
- Power Tool correctly displays non-contiguous enabled entries while preserving the real P-state number mapping.
- Keep the UserClient ABI unchanged; the separate 90°C thermal management issue is out of scope.

## 2. Confirmed Facts and Boundaries

- Current config is `standby=0` and `hibernatemode=0`; this round introduces no standby/hibernate-specific paths.
- Per-core writes of P-state definitions continue to use the existing `mp_rendezvous`; the work loop is responsible for serializing the calls.
- Protected fields are only bit63, FID, and DfsId. Voltage/IDD and similar fields may be legitimately adjusted by firmware and do not participate in drift detection.
- PStateCtl is a dynamic selector; only the write result is checked, and the read-back value is not required to remain unchanged.
- Entries disabled by the user must stay disabled; last-known-good is not a fixed "everything enabled" template.
- Invalid entries such as P3–P7 are not written back; the valid/invalid layout must also match the snapshot.
- No new locks, no IOLog inside the all-core barrier, no new panics, no automatic deployment or triggering of system sleep.

## 3. Implementation Tasks

### T1 Kernel: Verifiable P-State Table Read/Write ✅

- Add a "read-only, cache-untouched" internal mode to `dumpPstate()`.
- Add helper logic for protected-field comparison and cache commit.
- The explicit `writePstate()` is changed to check per-core write results and verify by read-back; the cache is updated only when verification succeeds, and an error is returned to the UserClient on failure.
- The table read successfully at initial boot becomes the initial cache; the table verified by the user becomes the subsequent sleep snapshot.

### T2 Kernel: Sink Wake Restore into the Work Loop with Bounded Retries ✅

- `setPowerState(1)` only sets the restore state, rebuilds the energy baseline, and resumes the work loop; it no longer performs MSR restore directly in the PM callback.
- The work loop's first wake tick performs the all-core write-back and immediate verification, then verifies once more after 50 ms to cover the brief firmware asynchronous reset window.
- Restore is attempted at most 5 times; on failure, a clear log is recorded outside the barrier and the last-known-good table is kept.
- Post-wake initialization no longer overwrites the restore snapshot with an unverified `dumpPstate()`, and no longer unconditionally clears the `PStateCtl` cache to zero.
- On the next sleep, restore/verification state that has not completed is canceled to avoid cross-cycle residue; the 5-attempt budget resets independently at each wake.
- Delayed-verification failure re-enters restore and consumes the same wake's budget; all intermediate failures emit debug logs outside the barrier, and the final failure emits a warning.
- Per-core write results are aggregated inside the all-core barrier; the read-back runs on the work loop calling core as a package-level cache-view check, without claiming to cover independent per-core drift.

### T3 App: Non-Contiguous Entries and Live Refresh ✅

- Iterate all 8 entries and filter for enabled ones instead of stopping at the first disabled entry.
- The regular `updatePStateDef()` refreshes both the raw definitions and the frequency cache.
- Save the real P-state numbers of enabled entries; map back to the original numbers on manual selection, avoiding writing P2 incorrectly as P1 after compressed display.

### T4 Review and Build ✅

- Use the configured External Review MCP to review the plan and code, fixing blocking issues.
- Run `./Scripts/build.sh --clean`, covering the project's standard Release four-scheme build and packaging.
- Check the final diff, generated files, and workspace state; do not create a Git commit.

### T5 Re-Review Findings Fix ✅

Based on the re-review of the 2026-11-17 uncommitted changes, fix the following issues:

- Write verification failure now returns `kIOReturnIOError`, distinguished from `kIOReturnNotPrivileged` for permission failures; the App no longer misreports verification failure as "insufficient permissions".
- Read-back verification only compares entries actually read successfully; failure is declared only when all reads fail. The cache also commits only successfully read entries, avoiding repeated false wake-restore failures caused by unreadable PSTATEDEF MSRs.
- `writePstate()` clears `pstateDumpPending` / `pstateDumpRetryExhausted` only after both write and verification succeed; a failed user write no longer cancels a pending supplementary dump.
- `wakePstateSkipInitDump` resets after being consumed by init, avoiding a future non-wake reinitialization silently skipping the P-State dump and `PStateCtl` zeroing.
- When the wake snapshot has no valid entries, restore is skipped directly instead of consuming the 5 retries and emitting a false failure warning.
- App: the P-State editor's `CpuDfsId` mask corrected from `0x1f` to `0x3f` (consistent with the kernel); skip frequency map drawing when no valid entries exist, avoiding force-unwrapping an empty array.
- Unresolved: when sleeping again within the wake-retry window, the memcpy of `sleepState.pstate` still races with the in-flight verification; kept as-is under the "no new locks" constraint, recorded in §5.

### T6 On-Hardware Acceptance (Performed by the User) ⏳

- After deploying the matching new kext and App, record the cold-boot raw values of P0/P1/P2.
- Perform short-sleep and long-sleep wakeups separately, confirming the enable bits and frequency fields match the pre-sleep values.
- Verify that entries disabled by the user remain disabled after wake.
- Check the restore success/failure logs; on failure, confirm the logs are visible and the drifted table is not silently adopted.
- Verify that Power Tool shows P0/P2 under a non-contiguous enabled table, and that manually selecting P2 writes the real index 2.

## 4. Acceptance Criteria

- Release build and packaging succeed, with no failures caused by new compilation warnings.
- The pre-sleep snapshot is not overwritten by unverified post-wake sampling.
- Write failure, read-back failure, or protected-field drift all enter bounded retries; the final failure is logged.
- No logs inside the barrier, no new locks, no UserClient ABI change.
- The App shows two options for P0 enabled / P1 disabled / P2 enabled and maps P2 correctly.
- When post-write read-back verification fails, the App shows a "verification failed" message rather than an insufficient-permissions message.
- Until the on-hardware sleep/wake acceptance is executed, the task stays at "implementation complete, pending on-hardware verification" without claiming the root cause has been eliminated in the field.

## 5. Risks and Rollback

- The SMU may asynchronously modify the table again after the delayed verification: this round provides only immediate + 50 ms double verification, with no permanent periodic rewriting; if on-hardware logs still show drift, continuous monitoring will be evaluated.
- The work loop and user-space explicit P-state writes keep the existing concurrency model; no new locks are introduced this round. Re-review confirmed two remaining windows: user writes locklessly clear the work loop's restore/re-check flags; when sleeping again during wake retries, the snapshot memcpy of `sleepState.pstate` may read torn values against the in-flight verification (window ~50 ms, consequence is one extra retry). If on-hardware logs show abnormal retries, serializing via the work loop's `runAction` will be evaluated.
- Restore is deferred by at most one wake tick with a 50 ms retry interval, avoiding added waits in the PM callback.
- On rollback, restore the 0.7.6 kext/App; the MSR table is volatile state, and a cold boot clears test-period modifications.

## 6. Execution Log

- 2026-11-17: Completed on-site read-only evidence gathering and requirements review; implementation started.
- 2026-11-17: T1/T2/T3 implementation complete. Wake restore and delayed re-check share the pre-sleep snapshot; after a user's explicit write verifies successfully, the old restore flow is canceled to keep the new table from being overwritten by the old snapshot.
- 2026-11-17: Plan review APPROVED; after external re-review of the code and a fix for the user-write rollback issue, APPROVED. The final code passes `./Scripts/build.sh --clean`; the four-scheme Release build and packaging succeed, artifact `build/Release.zip`, SHA-256 `2d2bbb601798c9aa46a17df3ffed759d36296d66a5ada39dbc0d113283f94820`.
- 2026-11-17: T4 complete; T6 on-hardware sleep/wake acceptance awaits execution after user deployment, so the task is not archived.
- 2026-11-17: Re-reviewed the uncommitted changes (local review), finding 1 user-visible regression and several robustness issues; completed the T5 fixes accordingly. `./Scripts/build.sh --clean` four-scheme Release build and packaging pass (0 error / 0 warning), artifact `build/Release.zip`, SHA-256 `4b6ab77dc9d9503e903c13f56355ade626812214e1229e156155c8dd1b1ec090`. The External Review MCP call timed out this time (600s) with no valid result; T6 on-hardware acceptance awaits execution after user deployment.
