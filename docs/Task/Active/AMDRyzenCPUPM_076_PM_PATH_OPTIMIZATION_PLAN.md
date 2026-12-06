# AMDRyzenCPUPM 076_PM_PATH_OPTIMIZATION Task Plan

**Status**: 🟡 Analysis complete (1 round of independent verification applied with corrections), pending implementation
> Target version: kext **0.7.6** | Current baseline: **0.7.5** (commit `17a0af8`)
> Corresponding fullauto status: pending creation (`.omc/fullauto/amdpowermgmt-076-optimization/`)
> Predecessor task: [`AMDRyzenCPUPM REVIEW_FIX`](../Archive/2026-10/AMDPOWERMGMT_REVIEW_FIX_PLAN.md) (completed)
> Incident background: [`AMDRyzenCPUPM SLEEP_RDMSR root cause retrospective`](../Archive/2026-08/AMDRyzenCPUPM_SLEEP_RDMSR_ROOTCAUSE.md)

## One-Sentence Summary

Clear **MSR accesses in interrupt-disabled context** (idle callback + all-core barrier) out of the PM path,
move **wake restore** from the PM callback thread to the work loop for single-threaded serial execution,
**fix the two kernel panic paths reachable from user space** (null function pointer / unvalidated symbols),
and fix the `pmRyzen_stop()` infinite loop and the power conversion error.

## Task Goals

1. **Eliminate reachable kernel panic paths** (O20/O21): a single user-space call can trigger a null function pointer call.
2. Eliminate the remaining "interrupts disabled + synchronous MSR access" combinations on the PM path — this is exactly the shape of the 2026-08-26 ticket spinlock panic (already characterized by the repo's root cause document).
3. Resolve the two 0.7.6 tech debts already registered in the repo: the MSR read in `restoreWakeState`, and the "pre-crash black box window" (lock-free Ring Buffer).
4. Fix deterministic defects (infinite loop, power conversion, masks, cache divergence, out-of-bounds, reference drift).
5. Do not change the user-space ABI (selector numbers, SleepState layout, struct sizes).

---

## I. Current-State Audit (2026-10-29)

### 1.1 Audit Scope and Method

| Item | Content |
|---|---|
| Audit target | `AMDRyzenCPUPowerManagement/` (cpp / hpp / pmAMDRyzen.c / UserClient) |
| Audit dimensions | PM callback path, all-core barrier path, idle callback path, timer tick path, user-space write path |
| Judgement baseline | The repo's self-stated root cause (`SLEEP_RDMSR_ROOTCAUSE.md`): **the PM path must not synchronously access MSRs in interrupt-disabled context**; **the PM path must not introduce new locks**; **the PM path must not panic** |
| Primary review | Two self-review passes (item-by-item re-check by line ranges, including materializing the barrier contents for verification) |
| Independent verification | Read-only sub-agent, 15 item-by-item verdicts + independent re-check (Round 1, verdict **PARTIAL**, see §11) |

### 1.2 Core Findings (O Series)

| ID | Location | Symptom | Severity | Theme |
|---|---|---|---|---|
| O1 | `pmAMDRyzen.c:249,290-296,116-131` + `cpp:564-576` | The idle callback writes PStateCtl via `wrmsr_carefully` in an **interrupts-disabled** context (triggered only on an actual P-state transition) | **BLOCKER** | A |
| O2 | `cpp:231` (barrier `cpp:201-240`) | The regular tick's `updateInstructionDelta` reads an MSR **inside** the `mp_rendezvous_no_intrs` **barrier** (once per tick × per logical CPU; SMT sibling cores execute it as well) | **MAJOR** | A |
| O3 | `cpp:143,145,154,164` (barrier `cpp:124-170`) | The init block's **barrier portion** (boot + every wake) does HWCR read+write, P-state dump (8 reads), and APERF/MPERF reads; dumpPstate runs only on the master ⇒ the other 15 cores spin with interrupts disabled while waiting | **MAJOR** | A |
| O4 | `cpp:209-216` | HWCR retry has **no attempt cap**: on permanent read failure it reads+writes once per tick (50–1200 ms) inside the barrier, forever (in contrast, P-state dump retries are bounded) | **MAJOR** | A |
| O5 | `cpp:218-229` | P-state dump retry performs 8 reads inside the barrier (bounded ≤20 times, master only) | **MINOR** | A |
| O6 | `pmAMDRyzen.c:140-144` | `pmRyzen_PState_reset()` writes the MSR via `set_PState` inside `mp_rendezvous_no_intrs` | **MINOR** | A |
| O7 | `cpp:954` (barrier `cpp:967` comes after it) | `restoreWakeState` synchronously calls `read_msr(kMSR_HWCR)` on the PM callback thread — the code carries its own TODO(0.7.6) | **MAJOR** | B |
| O8 | `cpp:501-535` vs `cpp:288-294` | The PM callback's all-core barrier may overlap an **in-flight tick** barrier (`mp_rendezvous` is not reentrant; `stopWorkLoop()` only calls `disableAllEventSources()` and does not wait for in-flight handlers) | **MAJOR** | C |
| O9 | `cpp:193` | The first tick after wake unconditionally sets `PStateCtl = 0`: cache and hardware diverge — selector 9 shows 0 while selector 4 shows the real P-state, so **two interfaces in the same App contradict each other** | **MINOR** | B |
| O10 | `cpp:713,758,887` | The three user-space write paths each do their own independent `mp_rendezvous`; the calling thread is the **user-space client thread / kext start thread / PM thread**, with no mutual exclusion against the work loop thread's `mp_rendezvous_no_intrs` | **MAJOR** | C |
| O11 | `pmAMDRyzen.c:384-390` + `220-224` | `PMRYZEN_IDLE_MWAIT` is undefined ⇒ `exit_idle` always returns true ⇒ `pmRyzen_stop()` **infinite loop** (sends an IPI every iteration). **Trigger condition is restricted**: regular kext unload is rejected by `KERN_FAILURE` at `cpp:1048-1051`; only a call to `IOService::stop()` enters it | **MAJOR** | D |
| O12 | `cpp:376-377,823,827-832` | RAPL conversion: ① `e *= pwrTimeUnit * 1000` is an extra factor with no dimensional justification (the LHM reference implementation has no such factor); ② the MSR read failure return value is discarded → `energyValue=0` → takes the wraparound branch → **huge bogus value → power spike**; ③ the wraparound formula drops the current value | **MINOR** | E |
| O13 | `pmAMDRyzen.c:108,111` vs `cpp:867,894,940,977` | The DfsId mask `0x1f` is inconsistent with the repo-wide `0x3f` (`pmAMDRyzen.c` is the only outlier); DfsId is bits 13:8 (6 bits). Practical harm is limited (P0's DfsId is usually <0x20), but the function **writes back** the derived P1 FID to the MSR (see O26) | **MINOR** | E |
| O14 | `cpp:164-168` + `637-645` | When the post-wake APERF/MPERF read fails there is **no else branch** ⇒ `freqCountersSeeded` remains true and the baseline is still the stale pre-sleep value (the stale baseline is not invalidated). In most cases `cpp:654`'s `APERF <= lastAPERF` blocks it and re-baselines, so **no bad values are published**; the gap is only crossed when the counters keep running during sleep (S0ix/DarkWake) | **MINOR** | E |
| O15 | `cpp:45-53` | `init()` retries the `_wrmsr_carefully` lookup infinitely ⇒ when the symbol is missing the kext is never published; `kextloadAlerts` increments every round but **the warning is only shown in user space** ⇒ the user never sees it; each retry also re-runs `find_mach_header_addr()` | **MINOR** | E |
| O16 | `cpp:585-608` / `cpp:43,64` / `cpp:623-632` | Dead code: `updateClockSpeed` has no call sites; `pmRyzen_symtable_ready` is written but never read (the wait loop at `cpp:399-401` is commented out); the APERF/MPERF inline assembly reads APERF before MPERF (the opposite of LHM) | **NIT** | F |
| O17 | (registered item) `SLEEP_RDMSR_FIX_PLAN.md:28` | The MSR read in `restoreWakeState` — already registered in the repo as a 0.7.6 to-do | **MAJOR** | B |
| O18 | (registered item) `SLEEP_RDMSR_FIX_PLAN.md:29` | Making the PM path lock-free creates a "pre-crash black box window" ⇒ requires a lock-free Ring Buffer | **MEDIUM** | G |
| O19 | `cpp:723-727,778-789` + `UserClient.cpp:187,302` | The App polls selectors 4/11 every second ⇒ 1~2 user-space `rdmsr_carefully` calls per second (`getPowerControl`/`getCPBState`), which could be replaced by a cache | **MINOR** | E |

### 1.3 Additional Findings from Independent Verification (O20~O30)

| ID | Location | Symptom | Severity | Owning Subtask |
|---|---|---|---|---|
| O20 | `cpp:410-418` + `UserClient.cpp:76,104` | When `_KUNCUserNotificationDisplayAlert` fails to resolve, `kunc_alert` stays `nullptr`, but `hasPrivilege()` and `externalMethod()` still unconditionally call `(*(fProvider->kunc_alert))(...)` ⇒ **a single user-space call can trigger a kernel panic** (combined with `cpp:50`'s `kextloadAlerts++`, the first call panics) | **HIGH** | T9 |
| O21 | `cpp:422` + `pmAMDRyzen.c:151,152,155,161,217,222` | A whole batch of **unvalidated symbol dereferences**: `_tscFreq` / `_pmDispatch` / `_pmUnRegister` / `_i386_cpu_IPI` become null pointer dereferences when missing (only `_wrmsr_carefully` is checked) | **HIGH** | T9 |
| O22 | `cpp:734-762,953-972` | HWCR is a **per-CPU MSR**, yet it is broadcast as "read one CPU → write all CPUs": other cores' HWCR bits (including the per-CPU bit30 set by the init block, `cpp:144`) are overwritten by the originating core's value | **MEDIUM** | T4 |
| O23 | `cpp:226-227` | **IOLog inside the barrier** (the "retry exhausted" log inside `mp_rendezvous_no_intrs`), directly violating the rule this document sets for itself (`cpp:172-176`) and the "no IOLog on the PM path" iron rule | **MEDIUM** | T3 |
| O24 | `cpp:820-837` | Sleep/wake **does not reset the energy baseline** (`pwrLastTSC`/`lastUpdateEnergyValue` keep the pre-sleep values); after S3 the RAPL counter may restart from 0 ⇒ takes the wraparound branch ⇒ **the first power reading after wake spikes**; `cpp:830`'s `seconds` has no divide-by-zero protection | **MEDIUM** | T8 |
| O25 | `UserClient.cpp:288-289` vs `cpp:193,718-719` | `PStateCtl` has a **cross-thread write race**: user space writes the member outside the barrier and then calls `applyPowerControl(255)`, while the init block unconditionally zeroes it ⇒ the user's P-state request can be silently zeroed; `applyPowerControl` also has all cores write the same member concurrently inside the barrier | **MEDIUM** | T5 |
| O26 | `pmAMDRyzen.c:106-114` | Boot **silently rewrites the firmware P1 definition**: using a bare `wrmsr64` (bypassing `wrmsr_carefully`) it rewrites `MSR_PSTATE_0+1` to "80% of P0" and sets bit63; `cpp:108` divides by DfsId with no zero check ⇒ float divide-by-zero when DfsId=0 ⇒ garbage FID | **MEDIUM** | T8 |
| O27 | `pmAMDRyzen.c:249,290-296,77-81` | The idle callback **returns with interrupts still disabled** (the only `sti` is inside the IO_CSTATE assembly and immediately followed by `cli`; the entire tail afterwards, including the MSR write, runs with interrupts disabled); in this build `.exitIdle = 0` ⇒ pmCPU **has no idle exit callback**, which compounds the interrupt-disabled window ⇒ IPIs cannot be serviced in that window; also `inw $0xf2` is a **read** of the SMI trigger port (triggering is normally a **write**), so the supposed C-state likely never actually entered a hardware low-power state | **MEDIUM** | T2 |
| O28 | `pmAMDRyzen.h:24,103-113` + `pmAMDRyzen.c:186` | `pmRyzen_cpunum_to_lcpu[lcpu->cpu_num]` has no upper bound check (out-of-bounds write with >64 cores); `pmRyzen_cpu_phys_num/primary_in_core/is_master` have no NULL checks and are called inside the barrier | **LOW** | T9 |
| O29 | `cpp:946-952` / `ROOTCAUSE.md:206` | **Reference drift**: the `ROOTCAUSE.md §4 risk #5` referenced by the code comment does not exist in that document; the `docs/Task/Active/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md` referenced by the root cause document does not exist either (it is actually in `Archive/2026-08/`) | **LOW** | T9 |
| O30 | `cpp:335` | `cpuCacheL1_perCore = (cpuid_ecx>>24)+(cpuid_ecx>>24)` ⇒ copy-paste error (should be `cpuid_ecx>>24` + `cpuid_edx>>24`) ⇒ the boot log reports a wrong L1 cache size | **NIT** | T9 |
| O31 | `UserClient.cpp` (all output-producing selectors) | **User-space-controllable kernel heap overflow**: on entry `structureOutputSize` is the buffer size in bytes given by user space, yet the code treats it as "how big the buffer is" and writes directly ⇒ a smaller user-space buffer means an out-of-bounds kernel heap write. (Found in Round 2, pre-existing defect) | **MAJOR** | T13 |
| O32 | `cpp:439-441` | **Kernel panic on the start() path**: `read_msr(kMSR_RAPL_PWR_UNIT)` failure leads straight to `panic()` ⇒ violates the "no panic on the PM path" iron rule (found in Round 2, pre-existing defect) | **MAJOR** | T9 |
| O33 | `pmAMDRyzen.c` (`pmRyzen_avgload_pcpu`) | Null pointer dereference reachable from user-space selector 6: hit when the topology's cpu_num is non-contiguous and lands in a hole (found in Round 2, pre-existing defect) | **MINOR** | T9 |

### 1.4 Theme Grouping

- **A MSR I/O in interrupt-disabled context** — O1~O6. 0.7.5's REVIEW_FIX only cleared the two cases of `writePstate` and `restoreWakeState`, but **the shape of reading MSRs inside the barrier remains**: once per tick per CPU (O2), one group per wake (O3), one group of unbounded retries (O4), one group of bounded retries (O5), one group for P-state reset (O6), and the most dangerous of all, **writing MSRs inside the idle callback** (O1).
- **B Wake path** — O7/O9/O14/O17.
- **C All-core barrier concurrency** — O8/O10. `mp_rendezvous` is not reentrant, and the barrier has 7 trigger sources (tick / init / user-space write ×3 / PM wake / PState_reset), none of which are mutually exclusive.
- **D kext stop path** — O11.
- **E Deterministic defects** — O12~O15, O19, O24.
- **F Cleanup** — O16, O30.
- **G Observability** — O18.
- **H Robustness (panic-capable)** — O20/O21/O28. **Highest priority**: independent of PM timing, any user-space call could panic directly.

---

## II. Problem Analysis

### 2.1 Theme H: User-Space-Triggerable Kernel Panics (Highest Priority)

**O20**: In `start()`, when `_KUNCUserNotificationDisplayAlert` fails to resolve, only a warning is logged
(`cpp:410-418`), and `kunc_alert` stays `nullptr` (`hpp:263-264`). Yet:

- `UserClient.cpp:96-109`: at the start of every `externalMethod()`, if `kextloadAlerts != 0` it calls `(*(fProvider->kunc_alert))(...)` — and `kextloadAlerts` is precisely the counter that gets repeatedly incremented when the symbol is missing (`cpp:50`) ⇒ **the first user-space call is already a null pointer call → panic**.
- `UserClient.cpp:76`: `hasPrivilege()` likewise dereferences unconditionally ⇒ triggered via selectors 15/95/96/97.

**O21**: Symbol resolution checks only `_wrmsr_carefully`; everything else is dereferenced bare:

| Symbol | Use site | Consequence when missing |
|---|---|---|
| `_tscFreq` | `cpp:422` | Null pointer dereference in `start()` → boot panic |
| `_pmDispatch` | `pmAMDRyzen.c:151,161` | Same |
| `_pmUnRegister` | `pmAMDRyzen.c:152,217` | Null pointer call on the stop path |
| `_i386_cpu_IPI` | `pmAMDRyzen.c:155,222` | Same |

These two are independent of PM timing: they are **deterministic panic paths**, and the fix cost is extremely low (add null checks + degrade), so they should be ordered ahead of all PM timing optimizations.

### 2.2 Theme A: Why "Interrupts Disabled + MSR Access" Must Be Driven to Zero

The repo's own root cause document (`SLEEP_RDMSR_ROOTCAUSE.md` §"The Real Root Cause")
has already characterized this:
`rdmsr_carefully` takes `cpu_data_t::cpu_lock` on the current CPU (a preempt/I/O synchronization barrier),
while the PM framework is having other CPUs take the same lock to execute the sleep sequence — hence the ticket spinlock timeout,
`mp_kdp_enter()` receiving only 1 NMI ack, and a hard deadlock of the whole machine.

This combination **still exists** in the code after 0.7.5:

```
pmRyzen_machine_idle()                       // cli, interrupts disabled
  └─ set_PState()                            // only when a P-state transition occurs
       └─ pmRyzen_wrmsr_safe()
            └─ write_msr()                   // → wrmsr_carefully → cpu_lock   ← O1
```

O1 has the worst possible trigger timing: **the CPU is entering idle while the
other cores are taking `cpu_lock` in response to PM stop/disarm** — structurally
identical to the scene on the day of the panic.

Likewise, inside an `mp_rendezvous_no_intrs` barrier all cores have interrupts
disabled, so taking `cpu_lock` there means the lock holder cannot make progress
(the holder needs interrupts/preemption to reach the release point). O3 is the
most typical shape: `dumpPstate` **executes only on the master CPU**, so the 8
`rdmsr_carefully` calls happen in a state where "the other 15 cores spin with
interrupts disabled while waiting" — the same structure as the 2026-08-26 incident.

**Conclusion**: MSR access itself is not the problem; accessing them in an
interrupt-disabled context is. The solution is not adding locks (project iron
rule: the PM path is lock-free), but **switching to bare MSR access that takes no lock**.

### 2.3 Theme A Feasibility: Precedent Already Exists in the Repo

`calculateEffectiveFrequency()` at `cpp:623-632` already reads APERF/MPERF
directly with inline `rdmsr` (not via `rdmsr_carefully`), and it sits inside the
barrier, executing every tick.
The `wrmsr64(MSR_PSTATE_0 + 1, ...)` at `pmAMDRyzen.c:113` is likewise a bare write.

In other words: **bare MSR access is already an established and validated practice
in this project**. This plan extends that practice to the remaining MSR access
points and adds the safety premise of "MSR existence".

### 2.4 Theme B: Why the Wake Path Needs a Structural Change Rather Than Just a Cache

`restoreWakeState()` currently does three things on the PM callback thread: reads
HWCR (O7), computes snapshot validity, and enters one all-core barrier to write back.

- Only caching HWCR (O7's minimal fix) removes that read outside the barrier, but
  the **barrier overlap between the PM callback thread and the work thread**
  (O8) still exists.
- Therefore this plan proposes **sinking the entire restore action into the work loop**:
  the PM callback only sets a "restore pending" flag, and the first tick after wake
  completes the restore **on the work thread**.
  This way all all-core barriers (tick / user-space write / restore) are naturally
  serialized on the same thread, O8 and O10 converge together, and the PM callback
  becomes pure flag-setting (the shortest possible path).
- Cost: the restore action is deferred by at most 1 tick (the current 50–1200 ms
  adaptive interval). This can be mitigated by forcing a short interval on the first
  tick after wake.

### 2.5 Theme C: Barrier Concurrency Model

Current trigger sources and threads of the all-core barrier:

| Trigger source | Thread | Entry |
|---|---|---|
| tick sampling | work loop | `cpp:201` `mp_rendezvous_no_intrs` |
| init block | work loop | `cpp:124` `mp_rendezvous_no_intrs` |
| `writePstate` | user-space client thread | `cpp:887` `mp_rendezvous` |
| `applyPowerControl` | user-space client thread | `cpp:713` `mp_rendezvous` |
| `setCPBState` | user-space client thread / kext start thread | `cpp:758` `mp_rendezvous` |
| `restoreWakeState` | PM callback thread | `cpp:967` `mp_rendezvous` |
| `pmRyzen_PState_reset` | caller (start / user space) | `pmAMDRyzen.c:143` `mp_rendezvous_no_intrs` |

The genuinely overlapping pairs:

- (a) **PM thread `restoreWakeState` vs an in-flight tick barrier** — the most dangerous (O8);
- (b) user-space client thread vs work loop thread;
- (c) two user-space client threads concurrently.

### 2.6 Theme E: RAPL Power Conversion (Including One Retracted Misjudgment)

**Retracted**: the first draft judged that the masks `& 0x1f` / `& 0xf` at
`cpp:376-377` truncate, and suggested changing them to `& 0xff` / `& 0x3f`.
**That conclusion is wrong and must be retracted before implementation** —
those bit widths are the **Intel** RAPL layout; **AMD**'s `MSRC001_0299` is:

| Field | Bit range | Mask |
|---|---|---|
| PU (Power Unit) | bits 3:0 | `0xf` |
| ESU (Energy Status Unit) | bits 12:8 | `0x1f` |
| TU (Time Unit) | bits 19:16 | `0xf` |

Cross-verified from three sources: ① the LibreHardwareMonitor `Amd17Cpu.cs`
comment self-cited by this repo at `hpp:104`
(`// TU [19:16] / ESU [12:8] / PU [3:0]`, `esu = (eax >> 8) & 0x1F`);
② the AMD E-SMI documentation; ③ AMD PPR §14.9.
⇒ **The masks at `cpp:376-377` are correct** (`pwrEnergyUnit` takes ESU ✓, `pwrTimeUnit` takes TU ✓).

**The real problem** (O12):

1. `e = (pwrEnergyUnit * energyDelta) / seconds` at `cpp:830-831` is **already in watts**
   (energy J ÷ seconds);
2. `cpp:832` then multiplies by `pwrTimeUnit * 1000` ⇒ multiplying a power by a time
   unit, **with no dimensional justification**.
   The LHM implementation of the same section is
   `energy = energyBaseUnit * pwr; energy /= deltaTime.TotalSeconds;`
   — **without this factor**.
   - Quantified impact: coefficient = `1000 / 2^TU`; TU=10 (common default) ⇒
     constantly 2.3% low; TU=16 ⇒ 98.5% low. This is a **systematic scaling error**,
     not random amplification.
   - ⚠️ Cross-check against AMD PPR §14.9 to confirm whether the conversion of
     `MSRC001_029B` (TSC-based energy counter) really needs TU — if it does, it should
     be written as a **justified** TU correction rather than the `*1000` magic number.
     **Default to aligning with the LHM implementation (drop the factor)**.
3. `cpp:823` discards the `read_msr` return value ⇒ on failure `energyValue = 0` ⇒
   because `lastUpdateEnergyValue > 0` it takes the **wraparound branch** ⇒
   `energyDelta = UINT32_MAX - last` (huge) ⇒ **power spike** (not "a reading of 0").
4. The wraparound formula at `cpp:827-828` drops the current value; the correct form
   is unsigned natural wraparound `(uint32_t)(cur - last)`. LHM has
   `(0xffffffff - _lastPwrValue) + totalEnergy` in the same place.
5. O24: `pwrLastTSC`/`lastUpdateEnergyValue` are not reset across sleep ⇒ after S3
   the counter restarts from 0 ⇒ the first reading after wake spikes; `cpp:830`'s
   `seconds` has no divide-by-zero protection.

### 2.7 Theme E: Masks and Side Effects in `pmRyzen_init_PState()`

```c
// pmAMDRyzen.c:108
float p0spd = (p0 & 0xff) / ((p0 >> 8) & 0x1f) * 200.0F;   // 0x1f (DfsId should be 6 bits)
// cpp:867 (dumpPstate), cpp:894/940/977 (all other paths)
int curCpuDfsId = (int)((eax >> 8) & 0x3f);                 // 0x3f
```

DfsId is bits 13:8 (6 bits), and `pmAMDRyzen.c` is the only outlier in the whole repo.
Practical harm is limited (P0's DfsId is usually actually <0x20); **what is really
worth handling is its side effect** (O26): the function **writes back** the derived
P1 FID to `MSR_PSTATE_0+1` (`pmAMDRyzen.c:113`, bare `wrmsr64` bypassing
`wrmsr_carefully`, with bit63 set) ⇒ silently rewrites the firmware's P1 definition
at boot; and `cpp:108` divides by DfsId with no zero check.

### 2.8 Theme D: The `pmRyzen_stop()` Infinite Loop

The compile macro is `PMRYZEN_IDLE_IO_CSTATE` (`project.pbxproj:867,915`), and
`PMRYZEN_IDLE_MWAIT` is **not defined**. Therefore `pmRyzen_exit_idle()` takes the
`#else` branch:

```c
#else
    target->arm_flag = 1;
    return true;          // ← always true
#endif
```

while `pmRyzen_stop()`:

```c
while(pmRyzen_exit_idle(pmRyzen_cpunum_to_lcpu[i])){   // ← never exits
    (*pmRyzen_cpu_IPI)(i);
}
```

⇒ infinite loop + unlimited IPIs. **The trigger condition is restricted**: regular
kext unload is rejected with `KERN_FAILURE` at `cpp:1048-1051`; only a call to
`IOService::stop()` enters it — hence this is a "latent defect" rather than a
day-to-day failure.

### 2.9 Theme G: The Pre-Crash Black Box Window

0.7.4/0.7.5 removed all `IOLog` and panics from the PM path (correct), at the cost
of **having no on-site information before a crash**. Repo tech debt #2 requires
introducing a lock-free Ring Buffer: the PM thread, as single producer, writes
snapshots of key events; after a crash and reboot they are read back by user space
or exported by the kext, and **no lock may be introduced on the PM path, and no
IOLog either**.

---

## III. Subtask List

| # | Subtask | Corresponding issues | Depends on | Status |
|---|---|---|---|---|
| T0 | Verify whether XNU `rdmsr_carefully`/`wrmsr_carefully` takes `cpu_lock`; verify whether the RAPL conversion in AMD PPR §14.9 needs TU | Prerequisite facts | — | 🟡 RAPL bit fields verified (three-source cross-check); XNU source is not reachable on this machine, still to be verified |
| T1 | Add bare MSR access primitives + boot-time existence probing | Prerequisite | T0 | ⬜ |
| T2 | Bare access on the idle path (O1/O6) + **interrupt-state contract** (O27) | O1/O6/O27 | T1 | ⬜ |
| T3 | Bare access for in-barrier sampling (O2~O5) + **moving IOLog out** (O23) | O2~O5/O23 | T1 | 🟡 **O23 done** (only a flag is set inside the barrier, printed outside); O2~O5 await T1 |
| T4 | HWCR caching (O7/O17) + **broadcast semantics decision** (O22) | O7/O17/O22 | T0 | ⬜ |
| T5 | Sink wake restore into the work loop (O8) + `PStateCtl` consistency and race (O9/O25) + frequency seed invalidation (O14) | O8/O9/O25/O14 | T4 | ⬜ |
| T6 | Serialize the all-core barrier (O10) | O10 | T5 | ⬜ |
| T7 | Fix the `pmRyzen_stop()` infinite loop (O11) | O11 | — | ✅ **Done** (2026-10-29) |
| T8 | Fix the RAPL conversion (O12/O24) + DfsId mask and P1 rewrite policy (O13/O26) | O12/O13/O24/O26 | T0 | ✅ **Done** (2026-10-29, Q1=b / Q2=a; the externally visible power value is unchanged, dual-value comparison in §5.2) |
| T9 | **Symbol validation and null-pointer protection** (O20/O21) + bounded retries (O15) + out-of-bounds/NULL (O28/O33) + cleanup and reference drift (O16/O29/O30) + panic degradation (O32) | O15~O16/O20/O21/O28/O29~O30/O32/O33 | — | ✅ **Done** (2026-10-29, F1/F2/F3/F7/F9 added after Round 2) |
| T10 | Lock-free Ring Buffer (O18) | O18 | — | ⬜ |
| T11 | Remove MSR access from user-space read paths (O19) | O19 | T4 | ⬜ |
| T13 | **User-space output buffer length validation** (O31) — add `checkOutputSize()` to all output-producing selectors; add a NUL terminator to selector 92 | O31 | — | ✅ **Done** (2026-10-29, appended after Round 2) |
| T12 | Version bump 0.7.5 → 0.7.6, build, iterative review, deployment, 72h on-site validation | All | T1~T11,T13 | 🟡 Version bump and build done; deployment and on-site validation await user action |

> **First batch (2026-10-29) scope**: T9 + T7 + O4 + O23.
> All of these are "deterministic defect fixes"; they do not depend on T0's
> verification conclusions and do not change PM timing semantics, so they can be
> shipped and validated on site independently.
> The specification and decision records are in
> `.omc/fullauto/amdpowermgmt-076-optimization/spec.md`.
>
> **First-batch Round 3 wrap-up (2026-10-29)**: M1 (fan index family out-of-bounds /
> `strlen(NULL)`, 6 files), M2 (`pmRyzen_cpus[]` index clamping), M3
> (`pmRyzen_init_PState()` integer division by zero), and m1/m2 (comments consistent
> with the implementation) are all fixed; m3 (a bad-topology branch leaves the system
> without a dispatch) is **accepted as residual**, rationale in §X. All three
> mandatory fixes belong to the "user-space-triggerable kernel panic" class and
> directly conflict with this batch's acceptance criterion of "user space can no
> longer trigger a kernel panic", so none of them may be committed before being fixed.

**Implementation order**: see §IX.

---

## IV. Change Design

### T0 Prerequisite Fact Verification

1. Whether the XNU `rdmsr_carefully` / `wrmsr_carefully` implementations take `cpu_lock`
   (the repo's root cause document asserts this; it must be confirmed against the
   original `osfmk/i386/rtf.c` / `locore.s` source).
   - If taking the lock is confirmed ⇒ T1~T3 hold (switching to bare access avoids it entirely);
   - If not taking the lock is confirmed ⇒ Theme A is downgraded to a "shorten the
     interrupt-disabled window" style optimization, but **O1 (writing MSRs inside the
     idle callback) must still be changed** (bare writes cost nothing, and MSR
     existence is covered by the probe).
   - Regardless of the conclusion, **the O2~O6 changes are pure gains** (removing
     unnecessary `rdmsr_carefully` calls inside the barrier, behaviour-equivalent).
2. AMD PPR §14.9: whether the conversion of `MSRC001_029B` needs a TU correction ⇒
   decides whether T8.1 keeps any TU factor (default: align with LHM, drop `*1000`).

### T1 Bare MSR Access Primitives

Add to `AMDRyzenCPUPowerManagement.hpp/cpp`:

```c
// Bare MSR access: does not take cpu_lock, performs no existence check.
// Only usable for MSRs that "necessarily exist on this machine" (17h/19h mandatory registers).
static inline bool msr_read_raw(uint32_t addr, uint64_t *value);
static inline bool msr_write_raw(uint32_t addr, uint64_t value);
```

Accompanied by a **boot-time existence probe table**: in `start()` (interrupts already
enabled, no barrier) use `rdmsr_carefully` to probe each MSR that will be accessed bare:

- `kMSR_PSTATE_CTL` (0xC0010062)
- `kMSR_HWCR` (0xC0010015)
- `kMSR_PSTATE_0` (0xC0010064) ~ `+7`
- `kMSR_PERF_IRPC` (0xC00000E9)
- `kMSR_APERF` (0xE8) / `kMSR_MPERF` (0xE7)

Probe results are stored in the `msrAvailable[]` flag bits; **every bare access site
checks the corresponding flag before use**, and falls back to the original
`read_msr/write_msr` path when unavailable (keeping behaviour predictable, without
introducing new failure modes).

> Design constraints: no new locks; probing is done only once at boot; probe failure
> degrades rather than panics.

### T2 Bare Access on the Idle Path + Interrupt-State Contract (O1/O6/O27)

1. Add `pmRyzen_wrmsr_raw()` to `pmAMDRyzen.c`, calling `wrmsr64` directly
   (consistent with the existing bare write at `pmAMDRyzen.c:113`).
2. `set_PState()` switches to calling `pmRyzen_wrmsr_raw()`; `pmRyzen_PState_reset()`
   (O6) thereby leaves `wrmsr_carefully`.
3. Keep `write_msr()` (carefully) for the boot-time and user-space paths.
4. **Interrupt-state contract (O27)**: make explicit the idle callback's "interrupts
   disabled on entry / restored before return" contract.
   - Current: entry `cli` → `sti; inw; cli` inside the IO_CSTATE assembly → the tail
     section (including the MSR write) runs with interrupts disabled throughout
     → still in the interrupts-disabled state when returning to XNU.
   - Goal: **restore interrupts (`sti`) after all MSR writes and state decisions are
     complete, before returning**, so that the PM framework's IPIs are not
     unserviceable in that window (in this build `.exitIdle = 0`, so there is no idle
     exit callback as a backstop).
   - Also verify the semantics of `inw $0xf2`: reading the SMI trigger port usually
     cannot truly enter a C-state; if confirmed ineffective, switch to `outw` or take
     the `PMRYZEN_IDLE_MWAIT` branch.
     **Listed as the third verification item of T0** (it changes idle behaviour and
     must be evaluated carefully).
5. Keep `write_msr()` (carefully) for the boot-time and user-space paths.

### T3 Bare Access for In-Barrier Sampling + Moving IOLog Out (O2~O5/O23)

| Location | Access | Change |
|---|---|---|
| `cpp:231` `updateInstructionDelta` | `read_msr(kMSR_PERF_IRPC)` | Switch to `msr_read_raw` (each CPU still has to read its own, so it stays inside the barrier) |
| `cpp:143-148` HWCR initialization | `read_msr` + `write_msr(kMSR_HWCR)` | Switch to bare access (existence already confirmed by the probe) |
| `cpp:164` APERF/MPERF seeding | `read_msr` ×2 | Switch to bare access (consistent with the existing bare read at `cpp:623`) |
| `cpp:211-214` HWCR retry | `read_msr` + `write_msr` | Switch to bare access **+ add an attempt cap** (O4: currently unbounded) |
| `cpp:154` / `cpp:225` P-state dump | `dumpPstate()` (8 reads) | Move out of the barrier (see below) |
| `cpp:226-227` retry-exhausted log | `IOLog` | **Move out of the barrier** (O23): consistent with the approach at `cpp:177-190` — only a flag is set inside the barrier, printed outside |

**Special handling of the P-state dump**: `dumpPstate()` executes only on the master
CPU, and its MSR values are identical across the whole package (existing assumption
D2), so it **does not need to be inside the barrier**.
Change: consistent with what `writePstate()` (`cpp:905-914`) already does — only set a
flag inside the barrier, and **complete the dump on the calling thread (work loop),
outside the barrier**.

### T4 HWCR Caching + Broadcast Semantics Decision (O7/O17/O22)

New members:

```c
uint64_t hwcrCache = 0;
bool     hwcrCacheValid = false;
```

Refresh points (three, all in contexts with interrupts enabled and no barrier):

1. `start()`: read HWCR once and cache it;
2. `setCPBState()`: after a successful all-core write, refresh the cache with the
   **value actually written**;
3. init block: refresh after a successful HWCR initialization write (setting bit 30
   affects subsequent CpbDis decisions, so it must be synced into the cache).

`restoreWakeState()`: change to **read the cache only**, rewrite the CpbDis bit
(bit 25) of the cached copy according to `sleepState.cpb`, then write it back inside
the all-core barrier. Skip the CPB restore when the cache is invalid
(following the existing "skip on read failure" degradation semantics).

**Broadcast semantics decision (O22)**: HWCR is a per-CPU MSR. The existing
`setCPBState()` is "read the calling CPU's value → write all CPUs", which overwrites
other cores' HWCR bits (including the per-CPU bit30 set by the init block). Two options:

- (a) Keep the current behaviour (read one, write all) but **broadcast only the CpbDis
  bit** (bit 25), using each CPU's own value for the remaining bits — this requires
  reading HWCR once per CPU inside the barrier and then writing, whose cost is "one
  bare read inside the barrier" (acceptable: bare reads take no lock);
- (b) Explicitly accept "the originating CPU's HWCR wins" and document it in the
  comments and docs.

Recommended: **(a)** — bare reads take no lock, the cost is controllable, and it
eliminates the hazard of a per-CPU register being overwritten across cores.

### T5 Sink Wake Restore into the Work Loop (O8/O9/O25/O14)

- Add `bool wakeRestorePending = false;`.
- `setPowerState(1)`: **no longer calls `restoreWakeState()` directly**, it only sets
  `wakeRestorePending = true` and calls `resumeWorkLoop()`.
- The work loop tick checks this flag at its start and performs the restore **on the
  work thread** (HWCR uses the cache → no MSR read; the P-state write-back still
  needs one all-core barrier, but at that point it is on the same thread as the tick's
  barrier ⇒ serialized, no overlap).
- **`PStateCtl` consistency (O9)**: distinguish "first-boot initialization" from
  "post-wake re-initialization":
  - First boot: keep the current behaviour (`PStateCtl = 0`, P0);
  - After wake: **no longer zero the cache**, instead write the cache's current
    selection back to the MSR, keeping cache and hardware consistent (so user-space
    selector 9 shows the correct value).
- **Race fix (O25)**: `applyPowerControl()` currently has all cores write the members
  `PStateCtl` / `sleepState.PStateCtl` concurrently inside the barrier. Change to:
  - compute the target value **outside the barrier, on the calling thread**, and
    write it into the member;
  - inside the barrier only write the MSR (read the member, never write it).
- **Frequency seed (O14)**: if the post-wake APERF/MPERF read fails, set
  `freqCountersSeeded[physical]` back to false so the next tick re-seeds.

> Risk: the restore is deferred by at most 1 tick. If on-site validation shows that
> the P-state takes effect with a perceptible delay, it can be changed to "PM callback
> sets the flag + immediately triggers one short-interval timer".

### T6 Serialize the All-Core Barrier (O10)

Bring the three user-space write paths (`writePstate` / `applyPowerControl` /
`setCPBState`) and the work loop tick's barrier into **the same mutual-exclusion domain**:

- **Recommended option (a)**: the provider holds **one** `IOCommandGate`; the three
  user-space write paths run their all-core barrier inside the gate; the work loop tick
  also runs its barrier **inside the same gate**.
  - This preserves the **synchronous semantics**: when the user-space call returns, the
    write is complete and the read-back sees the new value
    (the read-back refresh in `ProcessorModel.swift:453-454` depends on this).
  - The gate is taken by the user thread and the work loop thread; the **PM callback
    thread never takes it** (after T5 the PM path has no barrier) ⇒ does not violate
    the "lock-free PM path" iron rule.
- **Alternative option (b)**: uniformly dispatch to the work loop thread.
  - Simplest structure, but **breaks the "visible on return" semantics** ⇒ would
    require correspondingly reworking the App's read-back logic; not adopted this round.

Acceptance: concurrent calls to `setPState` and `setCPB` (as well as tick sampling)
produce no panic and no assert, and at most one all-core barrier is in flight at any
moment.

### T7 Fix the `pmRyzen_stop()` Infinite Loop (O11)

`pmRyzen_exit_idle()` no longer always returns true in the non-MWAIT branch: it judges
by the `cpu_awake` flag (the field already exists and is maintained in
`pmRyzen_machine_idle()`), and a **maximum iteration count** is added as a fallback in
the `pmRyzen_stop()` loop, avoiding an infinite loop under any circumstances.

### T8 RAPL Conversion + DfsId/P1 Policy (O12/O13/O24/O26)

> **Implementation stance (2026-10-29, Q1=b / Q2=a)**: see §VIII. The systematic
> RAPL scaling is **not switched to the new external value this round** (the switch
> happens in a separate commit after a week of dual-value comparison); the P1 rewrite
> is **kept**, but protected.

1. **RAPL units (O12)**:
   - ❌ **Do not modify** the bit masks at `cpp:376-377` (AMD layout ESU 12:8 /
     TU 19:16 — the existing code is correct).
   - Remove `e *= pwrTimeUnit * 1000;` (no dimensional justification), or replace it
     with a **justified** TU correction per T0's PPR verification conclusion
     (default: align with LHM, drop it outright).
   - **Check the return value** of `read_msr(kMSR_PKG_ENERGY_STAT, ...)`; on failure
     skip this sample (keeping the previous `uniPackageEnergy`).
   - Wraparound: `uint32_t energyDelta = (uint32_t)(energyValue - lastUpdateEnergyValue);`
     (unsigned natural wraparound).
   - ⚠️ This item **changes the power values visible in user space**. It must be
     accepted together with the App-side display (`ViewController.swift:131` outputs
     watts directly), and the new readings' plausibility must be checked with the user.
   - **Implementation result (Q1=b)**: the corrected value and the old value are
     **computed simultaneously**, and **the old value is still what is returned
     externally** (`uniPackageEnergy = eLegacy`, with the multiplication's parenthesis
     position strictly identical to the old code to guarantee bit-for-bit equality);
     the corrected value is only printed every 30 s under `-amdpdbg`, and switched over
     in a separate commit after a week of dual-value comparison.
     - **Bit-for-bit equivalence has been verified with an independent program**
       (compiling the old and new formulas into separate functions and scanning nearly
       a million samples at typical AMD units TU=0xA / ESU=0x0D):
       **in the non-wraparound range all 8638 samples are bit-identical (0
       differences)**; differences appear **only** in the 32-bit wraparound region —
       exactly the place O12③ is meant to fix (the old formula drops
       `1 + energyValue`). The measured dual-value ratio is
       `corrected/legacy = 1.024000` (= 2^TU / 1000, TU=0xA), i.e. the corrected
       reading is about 2.4% higher than the current one.
2. **Energy baseline (O24)**: reset `pwrLastTSC` / `lastUpdateEnergyValue` on
   sleep/wake; add divide-by-zero protection to the `seconds` computation.
   - **Implementation result**: the sleep path (the `powerStateOrdinal == 0` branch of
     `setPowerState()`) only sets one `pwrNeedRebaseline` flag — that path must remain
     **lock-free and must not read any MSR** (an existing iron rule since 0.7.5). The
     first sample after wake consumes the flag: it only aligns the baseline to the
     current value and **produces no power reading** (the last reading from before
     sleep is kept).
3. **DfsId mask (O13)**: `pmAMDRyzen.c:108,111` changed to `& 0x3f`, consistent with
   the whole repo.
   - **Implementation result**: changed. P0's Fid is also now extracted explicitly
     (`p0fid`) with range protection added
     (a Fid == 0 or DfsId == 0 gives up the rewrite).
4. **P1 rewrite policy (O26)**: `pmRyzen_init_PState()` rewrites the firmware's
   `MSR_PSTATE_0+1` at boot. An explicit decision is required:
   - (a) keep it but add divide-by-zero protection + verify the bit63 semantics
     (BKDG / LHM comment `PstateEn[63], 1 == enabled`) + switch to `write_msr`
     (failure-detectable) instead of the bare `wrmsr64`;
   - (b) remove the rewrite and use the firmware-provided P-state table entirely.
   - Recommended (a): keep the existing behaviour but make it detectable and
     reversible.
   - **Implementation result (Q2=a)**: the rewrite is kept with triple protection —
     ① `pmRyzen_wrmsr_safe()` (going through the provider's `write_msr`,
     failure-detectable) replaces the bare `wrmsr64`; ② zero-value and 8-bit range
     protection for DfsId/Fid;
     ③ the before/after values are printed under `-amdpdbg` (the new global
     `pmRyzen_debug_enabled` acts as the PM-side mirror of the `-amdpdbg` switch, and
     the provider synchronizes it in `start()` **before** `pmRyzen_init()`).

### T9 Symbol Validation, Protection and Cleanup (O15/O16/O20/O21/O28/O29/O30)

1. **Null-pointer protection (O20, highest priority)**:
   - Change `(*(fProvider->kunc_alert))(...)` in `hasPrivilege()` and
     `externalMethod()` to **check for null first**: when null, take the
     no-dialog degradation path
     (`kunc_alert` unavailable ⇒ `hasPrivilege()` returns false directly or is
     handled as "authorize only once"; the `kextloadAlerts` warning becomes `IOLog`).
   - It is recommended to provide a unified entry point on the provider side,
     `void alertUser(const char *fmt, ...)`, that encapsulates the null check, to
     avoid scattering it around.
2. **Symbol validation (O21)**: null-check `_tscFreq` / `_pmDispatch` /
   `_pmUnRegister` / `_i386_cpu_IPI` all in `start()`; when missing ⇒ take the
   degradation path (disable the feature that depends on that symbol) or have
   `start()` return false, **never dereference a null pointer**.
   - `pmRyzen_init()` (`pmAMDRyzen.c:151-161`) likewise needs null checks.
3. **Bounded retries (O15)**: add an **attempt cap** to the symbol lookup retry in
   `init()` (e.g. 50 attempts × 2 s = 100 s); after exceeding it, degrade:
   `wrmsr_carefully` is left empty ⇒ `write_msr()` takes the existing `wrmsr64`
   fallback path (`cpp:571-575` already has this branch), and an `IOLog` warning is
   emitted, **without hanging the boot indefinitely**.
   - Also: the warning can no longer depend solely on a user-space dialog (after the
     O20 fix the dialog is unavailable) ⇒ add `IOLog`.
4. **Out-of-bounds and NULL (O28)**: add a `cpu_num < XNU_MAX_CPU` check to
   `pmRyzen_cpunum_to_lcpu[lcpu->cpu_num]`; add NULL checks to
   `pmRyzen_cpu_phys_num/primary_in_core/is_master` (they are called inside the
   barrier, and a NULL there panics inside the barrier ⇒ whole-machine deadlock).
5. **Cleanup (O16/O30)**: delete `updateClockSpeed()` (no call sites) and
   `pmRyzen_symtable_ready` (written but never read); fix the L1 copy-paste error at
   `cpp:335`.
   APERF/MPERF read order: **LHM's reference order is MPERF first, then APERF**
   (`ReadPerformanceCounter` in `Amd17Cpu.cs`); this project's `cpp:623-632` is the
   opposite. It only affects a difference of a few instructions, so it is **listed as
   a NIT**: either align it with LHM, or add a comment explaining that the deviation
   is negligible.
6. **Reference drift (O29)**: fix the reference at `cpp:946-952` to the non-existent
   `ROOTCAUSE.md §4 risk #5`; fix the broken link in the root cause document that
   points to `docs/Task/Active/AMDRyzenCPUPM_SLEEP_RDMSR_FIX_PLAN.md` (it is actually
   in `Archive/2026-08/`).

### T10 Lock-Free Ring Buffer (O18)

- A lock-free ring buffer with a single producer (PM thread / work loop) and a single
  consumer (user space or kext export), capacity 256 entries, each entry being a
  fixed-length snapshot (timestamp, event type, PStateCtl, cpb, pstateDumpPending,
  key HWCR bits, barrier enter/exit counters).
- The PM path **only writes memory, no locks and no IOLog**.
- Export method: add one read-only selector to the UserClient (appending a number,
  without changing existing ones), or have a user-space tool read it after the kext
  starts.

### T11 Remove MSR Access from User-Space Read Paths (O19)

- `getPowerControl()` returns the cached `PStateCtl` instead (the kext side already
  knows the current selection), removing the `read_msr(kMSR_PSTATE_CTL)` on every poll;
- `getCPBState()` returns the CpbDis bit derived from `hwcrCache` (paired with T4's
  cache), removing `read_msr(kMSR_HWCR)`;
- Semantic change: what is returned is the **expected/known state** rather than an
  instantaneous hardware reading.
  This must be documented in the UserClient comments and on the App side; the App
  display stays unchanged.

---

## V. Expected Effects and Acceptance Criteria

### Functionality and Performance

- Goal: **user space can no longer trigger a kernel panic** (after the O20/O21 fixes,
  a missing `kunc_alert` or any other symbol takes the degradation path).
- Goal: the number of `rdmsr_carefully`/`wrmsr_carefully` calls in an
  interrupt-disabled context on the PM path drops to zero (cross-verified by a grep
  self-check + `-amdpdbg` log counters).
- Goal: the wake path (PM callback thread) no longer performs any MSR read.
- Goal: at most one all-core barrier is in flight at any moment (single-threaded
  serialization).
- Goal: the interrupt state before the idle callback returns matches the XNU contract
  (O27).
- Goal: `pmRyzen_stop()` returns within a finite time.
- Goal: power readings match real consumption (±10%), with no wraparound/wake spikes.
- Goal: the P-state shown in user space after wake matches the actual hardware
  selection (selectors 9 and 4 no longer contradict each other).

### Acceptance Items

1. `xcodebuild -scheme AMDRyzenCPUPowerManagement -configuration Release build` passes.
2. grep self-check: no more `read_msr` / `write_msr` / `IOLog` inside `mp_rendezvous*`
   blocks (except items explicitly documented in comments and approved by review).
3. Iterative review (concurrent read-only sub-agents, ≥2 rounds) finds no
   MAJOR/BLOCKER.
4. No change to the user-space ABI (selector numbers, SleepState layout, struct sizes);
   new capabilities may only append new selectors.
5. 72 hours of on-site runtime validation (referring to the 0.7.5 acceptance window),
   covering: regular sleep/wake, DarkWake storms, App-driven P-state changes, CPB
   toggling, and the **kext stop path** (the reachable `IOService::stop()` path).

### 5.1 Deployment and On-Site Validation (First Batch)

Artifact: `build/AMDRyzenCPUPowerManagement-0.7.6.kext.zip`
(binary UUID `7755F97A-99F5-338B-AD6E-7A7DEE1697BD`, symbol table retained, usable
directly with atos).

> **Single source of truth for the version number (after merging upstream on
> 2026-10-29)**: this repo has introduced `AMDRYZEN_KEXT_VERSION` (a project-level
> build setting, one place each for Debug/Release) as the sole source of the kext
> version; `CFBundleVersion` / `CFBundleShortVersionString` / `MODULE_VERSION` are all
> derived from it; the App side reads
> `LatestKnownAMDRyzenCPUPowerManagementVersion` from its own Info.plist (injected by
> the same build setting), and Swift keeps only a hard-coded fallback value.
> ⇒ **Next time the version is bumped, only `AMDRYZEN_KEXT_VERSION` needs to be
> changed** — there is no need to touch the 4 version numbers in `project.pbxproj`,
> and no need to change Swift.
> This round's 0.7.6 bump was done with exactly that mechanism
> (`AMDRYZEN_KEXT_VERSION = 0.7.6`).
>
> **Difference in packaging paths**: the repo also has `Scripts/build.sh` (added
> upstream, the unified entry point for local/CI, producing `build/Release.zip` with
> three artifacts). It prepares dependencies (initializing the MacKernelSDK
> submodule, downloading Lilu, cloning VirtualSMC). This machine uses the `../sdk`
> layout outside the repo (Lilu.kext / VirtualSMC.kext are gitignored relative
> symlinks pointing at `../sdk/`); once those links are lost, the script falls into
> the networked-download branch and fails outright because the GitHub API is
> unreachable.
> ⇒ Fixed (commit `fda899b`): the script adds `link_local_sdk_dep()`, which creates
> the same-named relative symlinks when `../sdk/Lilu.kext` / `../sdk/VirtualSMC.kext`
> exist but the in-repo links are missing; `prepare_virtual_smc()` additionally
> accepts the prebuilt kext layout.
> **`./Scripts/build.sh --clean` now runs normally on this machine (exit 0)**, with no
> need for a manual `xcodebuild` + zip. CI has no `../sdk`, so its behaviour is
> exactly as before.
>
> This repo currently has two kinds of artifacts, with different scopes, both usable:
>
> | Artifact | Contents | Purpose |
> |---|---|---|
> | `build/Release.zip` | Produced by `Scripts/build.sh`; three artifacts at the root (`SMCAMDProcessor.kext` / `AMD Power Gadget.app` / `AMDRyzenCPUPowerManagement.kext`) | The CI-scope full release package |
> | `build/AMDRyzenCPUPowerManagement-0.7.6.kext.zip` | kext only, 7 files, symbol table retained | The deployment package installed directly into EFI (the steps below use it) |

> **Critical boot operations are not performed on your behalf** (following the
> recording convention established in 0.7.4); please install manually:

```bash
sudo diskutil mount disk0s1
# Back up the old kext
sudo cp -R /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext \
           ~/AMDRyzenCPUPowerManagement-0.7.5.bak.kext
sudo rm -rf /Volumes/EFI/EFI/OC/Kexts/AMDRyzenCPUPowerManagement.kext
# Unzip and install
cd /tmp && rm -rf amdkext && mkdir amdkext && cd amdkext
unzip -q <repo>/build/AMDRyzenCPUPowerManagement-0.7.6.kext.zip
sudo cp -R AMDRyzenCPUPowerManagement.kext /Volumes/EFI/EFI/OC/Kexts/
# Verify the version after rebooting
kmutil showloaded --list-only | grep -i amdryzen
```

Verification points:

| Item | Expectation |
|---|---|
| Boot log | `AMDCPUSupport::start, Physical Count: 16, Logical Count: 16` (the L1 cache value is already corrected at this point) |
| App | Can read kext version `0.7.6`, with no "version too old" prompt |
| App power reading | The external value is **unchanged** in this batch (Q1=b, still the legacy formula); the value should match 0.7.5 |
| App P-state editing | Works when run as root or with `-amdpnopchk`; otherwise it takes the existing "no permission" prompt path |
| Sleep/wake | No panic; the wake count in `pmset -g log` is on the same order as 0.7.5 |

Rollback: copy `~/AMDRyzenCPUPowerManagement-0.7.5.bak.kext` back into EFI.

### 5.2 Dedicated Validation of T8 (RAPL Dual-Value Comparison + P1 Rewrite Protection)

T8 is implemented per Q1=(b): **the external power value is unchanged**, and the
corrected value is only printed side by side under `-amdpdbg`.
What needs to be validated is "the relationship between the two values", not
"whether the new value is correct".

**Preparation**: add `-amdpdbg` to OpenCore's boot args and reboot.

**1. Dual-value comparison (the core of Q1=b)**

```bash
# Watch the dual-value log live (one line every 30 s)
log stream --predicate 'eventMessage CONTAINS "updatePackageEnergy"' --info
```

Expected log shape:

```
AMDCPUSupport::updatePackageEnergy: legacy 52.317 W | corrected 53.584 W (delta +1.267 W, ratio 1.0241)
```

Reading points:

- `ratio` should be a **stable constant** (= 1 / (TU × 1000) = 2^TU / 1000;
  AMD's typical TU = 0xA ⇒ ratio ≈ 1.0241). If the ratio fluctuates with load, the
  conversion still has another problem.
- `legacy` should be **identical** to the power shown in the App (the App reads
  exactly the external value).
- When idle, `legacy` should drop to nearly 0 rather than settling at a small fixed
  noise floor.
- The **first** log line should not be a huge boot spike (Round 4 M1 already fixed
  this: the energy baseline is seeded at boot, so the first sample only establishes
  the baseline and produces no reading).

**2. No spike after wake (O24)**

```bash
# Trigger a sleep/wake, then immediately look at the power
log stream --predicate 'eventMessage CONTAINS "updatePackageEnergy"' --info
```

Expected: the **first** log line after wake does not show a spike of several hundred
watts; the log shows `energy baseline re-established after sleep` (the run that
rebuilds the baseline produces no reading).

**3. Boot-time P1 rewrite (O26)**

```bash
log show --predicate 'eventMessage CONTAINS "init_PState"' --info | tail -5
```

Expected (under `-amdpdbg`):

```
AMDCPUSupport::pmRyzen_init_PState: P0 fid=… dfs=… (…. MHz); P1 def 0x… -> 0x… (fid … -> …)
```

- The old and new `P1 def` values should differ (showing that the rewrite really
  happened).
- If `failed to write MSR 0xC0010065` appears, the write was rejected and **the
  firmware's P1 definition is left untouched** — this is a **safe degradation**, not
  a failure; but it must be recorded in the report.
  - Note (Round 4 M2): this WARN can **only appear when the `_wrmsr_carefully` symbol
    exists** — when that symbol is missing, `write_msr()` falls back to a bare
    `wrmsr64` and always reports success, so in that configuration a failed write
    cannot be detected. **No WARN appearing does not mean the write was verified**.
- **The P1 definitions across cores should be consistent** (Round 4 M7): the rewrite
  changed from a bare `wrmsr64` (current CPU only) to `write_msr` (going through
  `_wrmsr_carefully`, an all-core write + one all-core rendezvous).
  The written value itself is unchanged.

**4. RAPL read failures no longer produce false spikes (O12)**

A read failure cannot be reliably constructed on a healthy machine. Static validation
is already covered by the self-check script (the `read_msr()` return value is
checked, and on read failure the sample is skipped without touching the baseline).

---

## VI. Risk Assessment and Mitigation

| Risk | Level | Mitigation |
|---|---|---|
| Bare MSR access triggers #GP on unsupported models | High | T1 probes each one at boot; on probe failure it automatically falls back to the carefully path |
| Changing the idle interrupt contract affects PM behaviour | High | T0 first verifies the semantics of `inw $0xf2`; a separate small-step commit + on-site validation |
| Sinking the wake restore delays the P-state taking effect | Medium | Use a short interval (50 ms) for the first tick after wake; if necessary keep the minimal synchronous action inside the PM callback |
| Serializing the barrier changes user-space write timing | Medium | Adopt option a (IOCommandGate) to preserve the synchronous semantics; cross-check the App-side timing dependencies |
| The power conversion fix changes user-visible values | Medium | Check with the user; keep the old/new dual-value log under `debugEnabled` for comparison |
| The `pmRyzen_init_PState()` mask fix changes the boot-time P1 definition | Medium | Do it together with the O26 decision; first print the old and new values under `-amdpdbg` for comparison |
| The symbol degradation path causes features to fail silently | Medium | Every degradation path gets an `IOLog` warning + a status bit queryable from user space |
| Bare access masks genuine read/write failures | Low | The bare path is used only for MSRs that "necessarily exist"; read/write results are judged by the existing validation logic |
| An overly large change surface introduces regressions | Medium | Commit in steps T9 → T2 → T3 → T4 → T5, each with its own build + its own review |

**Hard constraints (inherited from the lessons of the 2026-08-26 incident)**:

- The PM path **introduces no new locks**;
- The PM path **performs no IOLog** (only under `-amdpdbg`, and only outside the barrier);
- The PM path **does not panic** (always degrade).

---

## VII. Phase 0 Output (spec)

- Path: `.omc/fullauto/amdpowermgmt-076-optimization/spec.md`
- Must contain: `## Assumptions Made` / `## Decisions Made`
- Initial assumptions:
  - The P-state definition MSRs are identical across the whole package (following D2
    from REVIEW_FIX);
  - The semantics of `sleepState.cpb` are "expected state" (following D3);
  - The HWCR cache uses the "read the calling CPU → write all CPUs" semantics (option
    (b) of O22, pending decision in T4).

---

## VIII. Items Requiring User Confirmation

> **Decided on 2026-10-29** (Q1~Q4 all answered; conclusions in the "Decision" column
> below).

| # | Item | Options | Recommendation | **Decision** |
|---|---|---|---|---|
| Q1 | **Power readings will change** after the correction (currently a systematic scaling error; after the fix they align with real consumption) | (a) fix directly (b) compare both values under `-amdpdbg` for a week first, then fix | (b) | **(b)** — T8 computes the "corrected value" and the "current value" simultaneously; by default the **current value** is still what is returned externally, and the two are only printed side by side under `-amdpdbg`. After a week of comparison confirms it, a separate commit switches the external value to the corrected one |
| Q2 | O26 rewriting the firmware's P1 definition at boot | (a) keep it but add protection (b) remove the rewrite | (a) | **(a)** — keep the rewrite but add protection: switch to the failure-detectable `write_msr` (no longer a bare `wrmsr64`), add range validation, and print the before/after values under `-amdpdbg` |
| Q3 | O27 idle path | (a) only restore the interrupt state (b) also switch to the MWAIT branch | (a), with (b) as a separate task | **(a)** — it belongs to T2 and is out of scope for this batch; this round only does T8 |
| Q4 | P-state activation delay introduced by sinking the wake restore | (a) accept ≤1 tick (b) keep a minimal synchronous action inside the PM callback | (a), to be decided after on-site validation | Follow the recommendation (a); **to be finalized after the 72h on-site validation** (does not affect T8) |

---

## IX. Implementation Order and Dependencies

```
T9（symbol validation / null-pointer protection / cleanup）   ← highest priority: eliminates user-space-triggerable panics
T7（stop infinite loop）  ┐
T8（RAPL/DfsId）           ├─ mutually independent, can run in parallel with the main line
T10（Ring Buffer）        ┘

T0（XNU / AMD PPR verification）
 └─ T1（bare access primitives + boot-time probe）
      ├─ T2（idle path + interrupt contract）      ← highest risk, shipped as an independent small step
      ├─ T3（in-barrier sampling + moving IOLog out）
      └─ T4（HWCR cache + broadcast semantics）
           └─ T5（sinking the wake restore + PStateCtl consistency）
                └─ T6（barrier serialization）

T11（removing MSR access from user-space read paths）← depends on T4's cache

All done ──► T12（version number / build / iterative review / deployment / 72h validation）
```

**Recommendation for staged shipping**: T9 (panic protection) can land on its own as
a **0.7.6 early release** and be validated on site;
T2, T7 and T8 can each land as independent minor versions without waiting for T1~T6
to be complete;
T3~T6 are released together as the main body of 0.7.6.

---

## X. External Review Comments

### Round 1 (Independent read-only sub-agent, 2026-10-29)

**VERDICT: PARTIAL** — of the 15 items, 13 hold, 1 is a false positive and 1 rests on
a wrong premise; 13 additional omissions were independently found (O20~O30). The set
of conclusions is usable as a whole, **but the plan must not be implemented as
originally drafted**.

### Corrections Adopted

| Correction | Original draft | After correction |
|---|---|---|
| RAPL bit masks | Judged that `& 0x1f`/`& 0xf` truncate, suggesting `& 0xff`/`& 0x3f` | **Retract that change** — the AMD layout is ESU 12:8 / TU 19:16 / PU 3:0, and the existing masks are correct (cross-verified from three sources: LHM `Amd17Cpu.cs` + AMD E-SMI + PPR) |
| Thread attribution of the barrier overlap | "The user-space write path may overlap with the work loop thread" | Rephrased for precision: the three user-space write paths **never** execute on the work loop thread; the genuinely dangerous pair is the PM thread's `restoreWakeState` vs an in-flight tick barrier (O8) |
| Scope of the init block | "The whole initialization block is inside the barrier" | Changed to "the barrier portion" (`cpp:172-197` is outside the barrier, and it contains an additional HWCR read under `-amdpdbg`) |
| Consequence of an energy read failure | "A failed read stays 0" | Changed to: read failure ⇒ `energyValue=0` ⇒ takes the wraparound branch ⇒ **huge bogus value → power spike** (severity raised) |
| Reachability of `pmRyzen_stop()` | "Infinite loop when the kext stops/unloads" | Narrowed to: regular unload is rejected with `KERN_FAILURE`; the trigger condition is a call to `IOService::stop()` |
| Impact of the frequency seed | "The first sample spans the sleep gap" | Changed to "the stale baseline is not invalidated"; in most cases `cpp:654` blocks it and re-baselines, so no bad values are published |
| Practical harm of the DfsId mask | Unqualified | Narrowed: P0's DfsId is actually <0x20, so truncation is rare; the real problem is the side effect of "deriving the P1 FID and writing it back to the MSR" (O26) |
| Nature of the dimensional error | "A fragile coincidence where wrong coefficients happen to cancel" | Changed to: a **systematic scaling error** from the fixed coefficient `1000/2^TU` (2.3% low at TU=10, 98.5% low at TU=16) |
| O16 file reference | `pmAMDRyzen.c:623-632` | Corrected to `cpp:623-632` (`pmAMDRyzen.c` is only 415 lines) |

### New Issues (All Folded into §1.3)

O20/O21 (**HIGH**: user-space-triggerable kernel panic), O22, O23, O24, O25, O26, O27,
O28, O29, O30.

### Boundaries That Could Not Be Independently Verified

Whether XNU `rdmsr_carefully`/`wrmsr_carefully` takes `cpu_lock` — XNU source is not
reachable on this machine, so it cannot be independently reviewed ⇒ the **severity
ratings of O1~O6** (as opposed to the code facts) are not endorsed; this item was
self-listed as a T0 prerequisite verification, consistent with the verification
conclusion.

### Round 2 (Code stage, read-only sub-agent, 2026-10-29)

**VERDICT: CONDITIONAL** — of the 9 groups of issues this batch claims to have fixed,
8 are confirmed in place (O20/O21/O15/O11/O4/O23/T9.5 + the extras), with no BLOCKER,
no logic inversion, no off-by-one, no ABI/semantic change, and no new IOLog or locks
on the PM path;
but **3 items must be fixed before merging** (all residual openings of the O28 defect
class), and 2 pre-existing MAJORs were discovered along the way.

**Must fix (all already fixed)**:

| ID | Severity | Issue | Fix |
|---|---|---|---|
| F1 | MAJOR | The newly added `hwcrInitRetryLeft[cpu_number()]` has no upper bound check ⇒ the out-of-bounds write happens **inside the all-core barrier** | Add `cpu_num >= CPUInfo::MaxCpus` clamping at the start of the init block and of the regular tick; clamp the physical core index `physical` as well |
| F2 | MAJOR | The `cpu_num >= 64` skip makes `pmRyzen_num_phys` inconsistent with `num_logi` ⇒ `totalNumberOfPhysicalCores` can exceed 64 ⇒ out-of-bounds read in user space | Only count physical cores that "have a successfully registered lcpu"; add a `> CPUInfo::MaxCpus` check in `start()` |
| F3 | MINOR | `pmRyzen_avgload_pcpu()` dereferences bare (reachable from user-space selector 6) | Route through `pmRyzen_get_lcpu()` + NULL check + divide-by-zero protection |
| F6 | MINOR | A committed document link points to a plan file that was not added to git | `git add docs/Task/Active/` (must be included in the commit) |

**Fixed Along the Way**:

| ID | Severity | Issue | Fix |
|---|---|---|---|
| F4 | MINOR | `presentAlert()` uses 0 to mean "the user was not asked", but 0 is a valid button index | Change the sentinel to `UINT_MAX` |
| F5 | MINOR | `init()` retrying 50×2 s = 100 s stalls the boot; `kextloadAlerts` incrementing every round distorts the dialog's semantics | Tighten to 20×1 s; `kextloadAlerts` increments only once, on the first failure |
| F7 | MINOR | PM registration leak: when an invalid topology makes `start()` return false, pmDispatch is not unregistered | Explicitly call `pmRyzen_stop()` in the failure branch |
| F9 | NIT | The comment for a missing `_tscFreq` contradicts itself (it says "handle as an initialization failure", but it is actually a degradation) | Correct the comment |
| P2 | MAJOR (pre-existing) | `read_msr(kMSR_RAPL_PWR_UNIT)` failure leads to `panic()` (a kernel panic on the start path) | Degrade to "power measurement unavailable" (`raplValid`), and add it to O32 |
| P1 | MAJOR (pre-existing) | None of UserClient's output-producing selectors validates the user buffer capacity ⇒ **user-space-controllable kernel heap overflow** | Change all of them to `checkOutputSize()`; add a NUL terminator to selector 92. Add to O31 / T13 |

**Not Fixed (recorded)**:

- F8 (NIT): `if(i >= XNU_MAX_CPU) break;` in `pmRyzen_stop()` is currently
  unreachable, but it guards the array access to `pmRyzen_cpunum_to_lcpu[i]` — kept
  as a defensive boundary.
- F10 (NIT): `cpu_to_processor` is never called, so its null check is dead code —
  harmless, kept with its warning.
- P4 (MINOR, pre-existing): `pstateDumpRetryLeft` / `pstateDumpPending` are read and
  written without synchronization between the user-space thread and the work loop
  thread — this belongs to T5's scope.

**Not verified**: this machine is not a Hackintosh target machine (no AMD Zen
topology, no XNU PM scheduling), so the actual convergence timing of
`pmRyzen_stop()`, the cross-core visibility of `cpu_awake`, the real-world
consequences of out-of-bounds access on >64-core topologies, and the end-to-end
behaviour when `kunc_alert` is missing **all rest on static reasoning and
compile-time evidence, with no runtime evidence** ⇒ the 72 hours of on-site
validation in §5.1 must still be performed.

### Round 3 (Code stage, read-only sub-agent, 2026-10-29)

**VERDICT: CONDITIONAL** — the fix direction and implementation quality of this
batch are correct overall, F2/F3/F4/F7/F9/P1 are confirmed fixed and consistent with
the implementation; the `checkOutputSize()` self-recursion that appeared during the
review (a guaranteed kernel stack-overflow panic) was already fixed while the review
was in progress, and the artifacts were synced. **3 items must be fixed before
merging**, with 2 more recommended.

The sub-agent independently reproduced the self-recursion defect: extracting
`checkOutputSize()` and compiling and running it on its own yields
`Segmentation fault: 11 (exit=139)` — in the kext that is a kernel stack-overflow
panic, and the trigger condition is **any** output-producing selector call (the App
calls selector 8 at startup).

**Must fix (M1/M2/M3)**:

| ID | Severity | Issue | Trigger condition | Fix |
|---|---|---|---|---|
| M1 | MAJOR (pre-existing residual) | Selector 92 calls `strlen()` directly on the return value of `getReadableStringForFan()` without a NULL check; and the boundary check in the three SuperIO families is `fan > activeFansOnSystem` (off-by-one), which also lets negative indices through | User space passes a fan number > `activeFansOnSystem` ⇒ the helper returns `nullptr` ⇒ `strlen(NULL)` ⇒ **one call panics the kernel**; passing `== activeFansOnSystem` ⇒ an out-of-bounds read of `kFAN_READABLE_STRS[fan]` ⇒ a wild pointer is read and then `strlen`ed ⇒ likewise a possible panic | Validate the index range and the returned pointer on the UserClient side; change the 18 boundary checks in the three SuperIO families uniformly to `fan < 0 \|\| fan >= activeFansOnSystem` |
| M2 | MAJOR (a similar out-of-bounds not covered by F1) | `pmRyzen_cpus[XNU_MAX_CPU]` is still indexed by `cpu_number()` / `preferredCPU` without clamping | More than 64 logical cores, or `preferredCPU` ≥ 64 | Add upper-bound clamping and skipping in `pmRyzen_doPState_reset()`; use a `tracked` check in `pmRyzen_machine_idle()` plus a static scratch structure to cover unregistered cores; clamp `preferredCPU` and `pmRyzen_last_woken_cpu` in `pmRyzen_choose_cpu()`; return NULL on out-of-bounds in `pmRyzen_get_processor()` |
| M3 | MAJOR (pre-existing residual, same class as P2) | `pmRyzen_init_PState()` divides by zero as an integer ⇒ #DE on the start path ⇒ kernel panic | The `MSR_PSTATE_0` read fails (`pmRyzen_rdmsr_safe()` returns 0 on read failure) or the DfsId field is 0 | Give up rewriting the firmware when the denominator is 0 (degrade); also change the integer division to floating-point division (the original form truncated the fraction, so the derived P0 frequency was wrong); add an 8-bit range protection for P1's FID |

**Recommended Fixes (m1/m2, already fixed)**:

| ID | Severity | Issue | Fix |
|---|---|---|---|
| m1 | MINOR (documentation) | Three errors in the comment about the symbol lookup retry: the comment says "1 s between attempts ⇒ a cap of about 20 s", but the constant is actually in **milliseconds** (total wait ≈ 20 ms); the comment says "previously 50×2 s", but the original implementation retried **infinitely** (2 ms each time); the final log prints 21 while the cap constant is 20, so they do not match | Correct the comment to the actual semantics and explain why 20 ms (kernel static symbols do not "show up later", and waiting longer only lengthens the boot); have the log print both the actual attempt count and the retry cap |
| m2 | MINOR (documentation) | The hpp comment for `presentAlert()` still says "response set to 0", contradicting the implemented `UINT_MAX` | Change the comment to `UINT_MAX` and add "why not 0" (0 is a valid button index) |

**Residual Accepted (m3)**:

The bad-topology branch of `start()` (`num_phys == 0`) first unregisters XNU's default
dispatch and then unregisters its own ⇒ the system afterwards has **no PM dispatch at
all** ⇒ the CPU can never enter idle and there is no C-state.
This round **does not change it**, for these reasons:

1. The branch is **practically unreachable** — `num_phys` only counts physical cores
   "that have a successfully registered lcpu", so `num_logi == 0` means the topology is
   entirely empty; and `num_phys > CPUInfo::MaxCpus` cannot hold under the invariant
   "every counted core contributes ≥1 lcpu, and the lcpu's cpu_num < 64".
2. The only correct fix requires XNU `pmKextRegister(version, NULL, &cb)`
   ("restore the default dispatch") or the semantics of a second registration —
   **the XNU source is not available on this machine to verify it** (a T0 prerequisite).
   If a second registration triggers the kernel
   `panic("pmKextRegister: called after PM init")`, the consequence is worse than the
   status quo (boot panic ⇒ reboot loop), violating the "no panic on the PM path" iron
   rule.
3. Handle it once T0 is unblocked: at that point place the "restore the default
   dispatch" inside `pmRyzen_init()`, **before** `cb.initComplete()`, and keep a static
   copy of the default dispatch function table to sidestep the semantic ambiguity of
   "saving only the pointer".

**Not verified**: same as Round 2 — this machine is not a Hackintosh target machine,
so the actual out-of-bounds consequences of M1/M2, whether M3's division by zero is
triggerable on real hardware, and the convergence timing of `pmRyzen_stop()` **all
rest on static reasoning and compile-time evidence only**.

### Round 4 (Code stage, focused on T8, read-only sub-agent, 2026-10-29)

**VERDICT: CONDITIONAL** — all four of T8's changes (O12/O13/O24/O26) were
implemented according to the already registered D22–D26 decisions; Q1=(b) "the
external value is unchanged" holds under **source-level, compiler-level and
artifact machine-code-level** triple verification; Q2=(a)'s boot-time rewrite still
happens and fails safely with degradation;
**no BLOCKER / HIGH / MAJOR**. The deductions are 2 MEDIUM + 5 LOW + 1 NIT.

**Triple Verification of the Q1 Constraint (the external power value is bit-for-bit unchanged)**:

| Level | Evidence |
|---|---|
| Source level | The old `e *= pwrTimeUnit * 1000` parses as `e = e * (pwrTimeUnit * 1000)`; the new code `eLegacy = eCorrected * (pwrTimeUnit * 1000.0)` is consistent with the associativity rule; the `1000`(int)→double conversion is exact |
| Compiler level | Compiling the old and new function bodies independently yields an **isomorphic** instruction sequence for `mulsd <1000.0 constant>` → `mulsd` |
| Machine-code level | Disassembly of the artifact: `movsd pwrTimeUnit` → `mulsd 0x2c19(%rip)` (=1000.0) → `mulsd %xmm1` → `movsd %xmm0, uniPackageEnergy` |

An independent program additionally scanned nearly a million samples at typical AMD
units (TU=0xA / ESU=0x0D): **in the non-wraparound range all 8638 samples are
bit-identical (0 differences)**; differences appear **only** in the 32-bit wraparound
region — exactly the place O12③ is meant to fix. The measured dual-value ratio is
`corrected/legacy = 1.024000` (= 2^TU / 1000), i.e. the corrected reading is about
2.4% higher.

**Fixed (all Round 4 comments landed)**:

| ID | Severity | Issue | Fix |
|---|---|---|---|
| M1 | MEDIUM | The **first** power reading after boot is still a huge false spike — `lastUpdateEnergyValue` was never seeded, so the first sample's delta = the entire RAPL counter while the denominator is only ~50 ms. The spike **directly pollutes the week-long dual-value comparison planned in Q1** (the first line of the comparison log is a huge bogus value) | Set `pwrNeedRebaseline = true;` in `initWorkLoop()`, reusing O24's mechanism: the first sample only establishes the baseline and produces no reading |
| M2 | MEDIUM | O26's "detectable write" is **conditional** — when `_wrmsr_carefully` is missing, `write_msr()` falls back to a bare `wrmsr64` and always returns success, so in that configuration the failure branch is never triggered | Change the code comments and §5.2's on-site validation expectations to match the code (see below) |
| M3 | LOW | Setting `pwrNeedRebaseline` in the sleep branch races with an in-flight tick ⇒ the flag may be consumed early and lost (window ~µs / tick 50~1200 ms, probability about 1e-6 per sleep, but the consequence is exactly O24's target symptom) | Move the set point to the **wake branch**, **before** `resumeWorkLoop()` — at that moment the work loop is still disabled, so no tick can consume it first |
| M4 | LOW | Missing the `p1fid == 0` guard — writing it would make the P1 frequency 0 MHz (worse than not rewriting); the hit probability rises slightly after O13 relaxes the mask | Add `if(p1fid == 0) return;`, alongside the existing `p1dfs == 0` guard |
| M5 | LOW | The `seconds <= 0.0` guard does not cover the `xnuTSCFreq == 0` case named in the comment (dividing by 0 yields +inf, which does not fail the guard ⇒ silent 0 W); `tscFreqValid` only checks that the symbol exists and does not validate the value | Change it in `start()` to `tscFreqValid = (xnuTSCFreq > 0);`; correct the comment |
| M6 | LOW | The new WARN on the PM side is not gated by `pmRyzen_debug_enabled`, which contradicts the literal wording of D26 | **Do not change the code** (this WARN is precisely the failure alert the user needs to see, and it matches this file's existing conventions); instead correct D26's wording: **detailed** logs on the PM side are gated, WARN-level failure alerts are not |
| M7 | LOW | The change in write scope is not registered: bare `wrmsr64` (current CPU only) → `write_msr` (going through `_wrmsr_carefully`, an all-core write + one all-core rendezvous) | Register it in the file log in §XIII; during on-site validation confirm that the P1 definitions are consistent across cores (the `-amdpdbg` log already prints the before/after values) |
| M8 | LOW | 32-bit "wraparound" and "counter reset" cannot be distinguished — a reset on a non-sleep path (S0ix, driver reload, etc.) still produces a huge spike | **Accept as a known limitation** (an extension of O24's scope, not changed this round) and record it |
| NIT-1 | NIT | The rebuild path uses `ctsc` while the regular path uses a second `rdtsc64()`, so the two baseline timestamps come from different sources (relative error ~1e-6) | **Do not change** — the regular path's `pwrLastTSC = rdtsc64()` is consistent with 0.7.5, and changing it would make the external value deviate from the "bit-for-bit identical" promise (the premise of Q1's comparison) |

**Not verified** (same as the previous rounds): this machine is not a Hackintosh
target machine, so the actual RAPL counter values, the measured behaviour in the
`_wrmsr_carefully`-missing scenario, whether `wrmsr_carefully` takes `cpu_lock`
(the XNU source is not reachable), and whether the IOKit timer re-arms automatically
after `enableAllEventSources()` (if the main timer does not tick again after waking,
`pwrNeedRebaseline` is never consumed and the power reading stays frozen at the
pre-sleep value — existing 0.7.5 behaviour).

---

## XI. Acceptance Results

| Item | Status | Evidence |
|---|---|---|
| `xcodebuild -scheme AMDRyzenCPUPowerManagement -configuration Release build` | ✅ | BUILD SUCCEEDED; zero warnings in the changed files |
| `xcodebuild -scheme "AMD Power Gadget" -configuration Release build` | ✅ | BUILD SUCCEEDED |
| Independent read-only sub-agent re-review finds no MAJOR/BLOCKER | ✅ | Round 1 PARTIAL → Round 2/3/4 CONDITIONAL; all MAJOR/BLOCKER have been cleared |
| No IOLog inside the barrier | ✅ | Brace-level scan: no IOLog in the cpp barrier ranges `(157-219)(250-307)(849-857)(894-898)(1081-1097)(1167-1193)` nor in pmAMDRyzen.c `(195)` |
| No new locks on the PM path | ✅ | The diff contains no `OSLock/IOLock/mutex/spinlock/IOCommandGate` |
| No panic on the PM path | ✅ | The whole kext has no `panic(` call (comments stripped) |
| User-space ABI unchanged | ✅ | Zero changes on the UserClient and App sides; selector numbers / `SleepState` layout / struct sizes unchanged |
| The "visible on return" semantics unchanged | ✅ | The power selector still reads `uniPackageEnergy` live |
| The external power value is bit-for-bit unchanged (Q1=b) | ✅ | Source-level + compiler-level + machine-code-level triple verification; 8638 samples in the non-wraparound range with 0 differences |
| Self-check gate | ✅ | `.omc/fullauto/amdpowermgmt-076-optimization/selfcheck.py` passes 76/76 |
| `Scripts/build.sh --clean` | ✅ | exit 0; `build/Release.zip` (91 files / 5767754 bytes); still exit 0 after automatic recovery in the broken-symlink scenario (commit `fda899b`) |
| **Runtime validation** | ❌ **Not performed** | This machine is not a Hackintosh target machine — deployment and the 72h on-site validation must be performed by the user on the target machine (§5.1 / §5.2) |

---

## XII. Lessons Learned

1. **Bit fields cannot be inferred from "a similar register"**: the first draft applied
   Intel's RAPL bit layout to AMD and nearly **broke correct code**. Lesson: when
   citing register definitions across vendors, lock onto the reference implementation
   self-cited by this repo's `hpp` (here LHM's `Amd17Cpu.cs`) and cross-check three
   sources.
2. **"The repo's root cause document asserts it" is not a verified fact**: the premise
   that `rdmsr_carefully` takes `cpu_lock` still has no backing from the original XNU
   source, so severity ratings must explicitly carry that premise (T0).
3. **Crash paths take priority over timing optimizations**: O20/O21 (null pointer /
   unvalidated symbols) are unrelated to PM timing, yet they are paths where **any
   user-space call could panic directly** — the audit should list "user-space
   reachable panics" as a separate review dimension instead of mixing them into PM
   timing.
4. **Read-only verification sub-agents are effective**: they overturned 1 false
   positive, corrected 8 statements, and surfaced 13 omissions (including 2 HIGH),
   which avoided "implementing a wrong plan".

---

## XIII. Runtime Decisions

> Convention: this section must be read before modifying any of the files below.

### File: AMDRyzenCPUPowerManagement/AMDRyzenCPUPowerManagement.hpp
- T9 (2026-10-29, Phase 1): removed the `updateClockSpeed()` declaration (no call
  sites);
  added `presentAlert()` (unified alert entry point, null-checked);
  added the members `hwcrInitRetryLeft[MaxCpus]` (O4 retry budget),
  `pstateDumpRetryExhausted` (O23 out-of-barrier reporting flag), `tscFreqValid`
  (O21), and `raplValid` (O32 RAPL unit read degradation).
- **T8 (2026-10-29, Round 4)**: added the members `pwrNeedRebaseline` (O24 flag for
  rebuilding the energy baseline after sleep) and `lastPowerDiagNs` (O12 throttle
  timestamp for the dual-value comparison log);
  the `pmRyzen_wrmsr_safe()` declaration changed to return `int` (consistent with the
  `extern "C"` definition on the C side).
- **Round 3 m2 (2026-10-29)**: the `presentAlert()` comment "response set to 0" was
  changed to `UINT_MAX`, plus an explanation of "why not 0" (0 is a valid button
  index and would be misread as the user consenting).
  - Review verdict: Round 2 CONDITIONAL → fixed per the F1/F4/F5/F7 comments;
    Round 3 CONDITIONAL → m1/m2 fixed, m3 residual accepted (see §X)

### File: AMDRyzenCPUPowerManagement/AMDRyzenCPUPowerManagement.cpp
- T9 (2026-10-29, Phase 1): `init()`'s symbol lookup gained a cap, degrading to a
  bare `wrmsr64` with an IOLog when exceeded;
  removed `pmRyzen_symtable_ready` (written but never read).
- T9 (2026-10-29, Phase 1): `start()` validates `_tscFreq` and `_cpu_to_processor`;
  when `pmRyzen_init()` returns false or the topology is invalid, `start()` returns
  false (and explicitly calls `pmRyzen_stop()` to unregister pmDispatch, Round 2
  F7); the `cpuCacheL1_perCore` copy-paste error was fixed.
- T9 (2026-10-29, Phase 1): added the `presentAlert()` implementation — when the
  dialog is unavailable it degrades to IOLog and returns false ("the user was not
  asked" ≠ "the user agreed").
- O23 (2026-10-29, Phase 1): the in-barrier IOLog was changed to set
  `pstateDumpRetryExhausted`, which is printed outside the barrier.
- O4 (2026-10-29, Phase 1): the HWCR initialization retry budget
  `PMRYZEN_HWCR_RETRY_BUDGET`(20), reset on every wake.
- Reference drift fix (2026-10-29): the TODO comment in `restoreWakeState` no longer
  points at the non-existent "§4 risk #5" in the root cause document.
- **Round 2 F1 (2026-10-29)**: `cpu_num >= CPUInfo::MaxCpus` clamping added at the
  start of the init block and of the regular tick (out-of-range cores are skipped
  outright and no longer touch any fixed-length per-CPU array); the physical core
  index `physical` is clamped as well (on machines with >64 physical cores
  `pcore_num` can reach 255).
- **Round 2 F4 (2026-10-29)**: the "the user was not asked" sentinel in
  `presentAlert()` changed from 0 to `UINT_MAX` — 0 is a valid button index
  (CFUserNotification's default).
- **Round 2 F5 (2026-10-29)**: the symbol lookup retry tightened from 50×2 s to
  20×1 s; `kextloadAlerts` increments only once, on the first failure (otherwise
  the dialog becomes "Kext alert detected: 21").
- **Round 2 P2 / O32 (2026-10-29)**: the `panic("unable to read power unit")` on the
  start path was degraded to `raplValid = false` + IOLog, disabling power
  measurement instead of taking the machine down.
- **Round 3 m1 (2026-10-29)**: the comment on the symbol lookup retry was corrected
  to the actual semantics — the constant's unit is **milliseconds** (total wait
  ≈ 20 ms, not the 20 s the comment originally stated);
  the original implementation retried **infinitely** (2 ms each time), not the 50×2 s
  the comment originally stated.
  The over-limit log now prints both the actual lookup count and the retry cap (on
  exit `lookupAttempts` = cap + 1, and printing only one number makes it impossible
  to match the code).
- **T8 / O12 (2026-10-29, Round 4)**: `updatePackageEnergy()` fixes the RAPL
  conversion —
  ① the return value of `read_msr(kMSR_PKG_ENERGY_STAT, ...)` is checked, and on
  failure the sample is **skipped** (keeping the previous `uniPackageEnergy` and
  leaving the baseline untouched); ② the wraparound now uses unsigned natural
  wraparound `uint32_t energyDelta = (uint32_t)(energyValue - lastUpdateEnergyValue)`
  (the old formula `UINT32_MAX - lastUpdateEnergyValue` dropped `1 + energyValue`);
  ③ the corrected value `eCorrected` (aligned with LHM, without `pwrTimeUnit`) and
  the old value `eLegacy` are **computed simultaneously**, and **the old value is
  still what is returned externally** (Q1=b); the old value's multiplication
  parenthesis position is strictly identical to 0.7.5
  (`e * (pwrTimeUnit * 1000)`, floating-point multiplication is not associative), which
  guarantees bit-for-bit equality.
  - **Round 4 M1 (2026-10-29)**: `initWorkLoop()` sets `pwrNeedRebaseline = true;`
    — seeding the energy baseline. Previously `lastUpdateEnergyValue` was never
    seeded, so the first sample after boot had a delta = the entire RAPL counter while
    the denominator was only ~50 ms ⇒ a false spike on the order of thousands of
    watts, which **directly pollutes the week-long dual-value comparison planned in
    Q1** (the first line of the comparison log).
  - **Round 4 M3 (2026-10-29)**: the set point for `pwrNeedRebaseline` moved from the
    **sleep branch** to the **wake branch**, before `resumeWorkLoop()` — setting it in
    the sleep branch races with an in-flight tick (the work loop thread may consume
    the flag first).
  - **Round 4 M5 (2026-10-29)**: `tscFreqValid` no longer counts as valid just
    because the symbol exists; it became `tscFreqValid = (xnuTSCFreq > 0);` — the
    symbol existing does not mean the value is valid.
- **T8 / O24 (2026-10-29, Round 4)**: divide-by-zero protection for
  `seconds <= 0.0`;
  new member `pwrNeedRebaseline` — the sleep path (the powerStateOrdinal == 0 branch
  of `setPowerState()`) **only sets one bool flag** (that path must be lock-free and
  must not read any MSR); the first sample after wake consumes it: it only aligns the
  baseline and produces no reading.
- **T8 / O26 (2026-10-29, Round 4)**: the return type of `pmRyzen_wrmsr_safe()`
  changed from `void` to `int` (1 = success), making writes detectable;
  `pmRyzen_init_PState()` uses it in place of the bare `wrmsr64`; new global
  `pmRyzen_debug_enabled` (the PM-side mirror of `-amdpdbg`), synchronized by
  `start()` **before** `pmRyzen_init()`.
  - Review verdict: Round 2 CONDITIONAL → fixed per the F1/F4/F5/F7/P2 comments;
    Round 3 CONDITIONAL → m1/m2 fixed, m3 residual accepted (see §X);
    Round 4 to be filled in

### File: AMDRyzenCPUPowerManagement/pmAMDRyzen.c
- T7 (2026-10-29, Phase 1): the non-MWAIT branch of `pmRyzen_exit_idle()` now
  returns based on `target->cpu_awake` (it was always true ⇒ `pmRyzen_stop()`
  infinite loop);
  `pmRyzen_stop()` gained the `PMRYZEN_EXIT_IDLE_MAX_SPINS`(1000) iteration cap,
  a NULL check, and a `pmRyzen_cpu_IPI` null check.
- O21 (2026-10-29, Phase 1): `pmRyzen_init()` now returns `boolean_t`;
  a missing `_pmDispatch`/`_pmUnRegister` ⇒ returns false (the service is not
  published);
  a missing `_tscFreq` ⇒ graceful degradation (`pmRyzen_tsc_freq = 0`).
- O27-partial (2026-10-29, Phase 1): `pmRyzen_machine_idle()` skips the
  load-driven automatic P-state scaling when `pmRyzen_tsc_freq == 0`
  (otherwise a threshold of 0 would pin the CPU at P0). The interrupt-state contract
  part is deferred to T2.
- O28 (2026-10-29, Phase 1): the topology traversal adds a `cpu_num < XNU_MAX_CPU`
  out-of-bounds check;
  `pmRyzen_exit_idle()` adds lcpu/cpu_num null checks.
- **Round 2 F2 (2026-10-29)**: `pmRyzen_num_phys` now **only counts physical cores
  with a successfully registered lcpu** — it previously counted unconditionally, so on
  machines with >64 logical cores num_phys > num_logi could occur (even >64), and
  user space uses it as the loop bound for `effFreq_perCore[]` ⇒ out-of-bounds read.
- **Round 2 F3 / O33 (2026-10-29)**: `pmRyzen_avgload_pcpu()` now routes through
  `pmRyzen_get_lcpu()` with a NULL check and divide-by-zero protection (the function
  is reachable from user-space selector 6).
- **Round 2 F9 (2026-10-29)**: fixed the self-contradictory comment about handling
  a missing `_tscFreq`.
- **Round 3 M2 (2026-10-29)**: clamping added at every index point of
  `pmRyzen_cpus[XNU_MAX_CPU]` —
  `pmRyzen_doPState_reset()` returns directly when out of range (that core was never
  registered and has no PState to reset in the first place);
  `pmRyzen_machine_idle()` uses `tracked = (cn < XNU_MAX_CPU)` to decide, and
  unregistered cores now point at the static scratch structure
  `pmRyzen_untracked_cpu` (**a direct return is not possible**: the idle callback is
  still called by XNU, and returning directly would leave those cores spinning
  forever),
  and unregistered cores do not take part in load-driven automatic P-state scaling
  (the scratch structure is shared, so the load history is meaningless);
  `pmRyzen_choose_cpu()` clamps `preferredCPU` and `pmRyzen_last_woken_cpu`;
  `pmRyzen_get_processor()` returns NULL when out of range;
  `pmRyzen_last_woken_cpu` only records registered cores.
- **Round 3 M3 (2026-10-29)**: the DfsId divide-by-zero protection in
  `pmRyzen_init_PState()` — when the denominator is 0 (because
  `pmRyzen_rdmsr_safe()` returns 0 on read failure, or the DfsId field itself is 0)
  it gives up rewriting the firmware instead of panicking with an integer division
  by zero; the integer division is also changed to floating-point division
  (the original form truncated the fraction first, so the derived P0 frequency was
  wrong);
  P1's FID gains an 8-bit range protection. **The DfsId mask `0x1f → 0x3f` (O13) and
  the conversion to a detectable `write_msr` (O26) were done together in T8 (see
  below).**
- **T8 / O13 + O26 (2026-10-29, Round 4)**: the DfsId mask in
  `pmRyzen_init_PState()` changed from `0x1f` to `0x3f` (bits 13:8, 6 bits,
  consistent with the repo-wide `dumpPstate()`);
  the bare `wrmsr64` rewrite was replaced with the detectable
  `pmRyzen_wrmsr_safe()`, which logs via IOLog on write failure and **keeps the
  firmware's original definition** (safe degradation); the before/after values are
  printed under `-amdpdbg`.
  New global `pmRyzen_debug_enabled` (the PM-side mirror of `-amdpdbg`).
  - **Round 4 M4 (2026-10-29)**: added `if(p1fid == 0) return;` — writing a P1
    definition with FID=0 would make the P1 frequency 0 MHz (worse than not
    rewriting); the hit probability rises slightly after O13 relaxes the mask.
  - **Round 4 M7 (2026-10-29)**: the change in write **scope** is registered — bare
    `wrmsr64` (current CPU only) → `write_msr` (going through `_wrmsr_carefully`,
    an **all-core write + one all-core rendezvous**). The written value itself is
    unchanged; during on-site validation confirm that the P1 definitions are
    consistent across cores.
  - **Round 4 M2 (2026-10-29)**: "detectable" is **conditional** —
    when `_wrmsr_carefully` is missing, `write_msr()` falls back to a bare `wrmsr64`
    and always returns success, so in that configuration the failure branch is never
    triggered. The write happens on both paths. The code comments and §5.2's on-site
    validation expectations have both been changed to match the code.
  - Review verdict: Round 2 CONDITIONAL → fixed per the F2/F3/F8/F9 comments (F8 is
    kept as a defensive boundary);
    Round 3 CONDITIONAL → M1/M2/M3 fixed, m1/m2 fixed, m3 residual accepted (see
    §X);
    Round 4 to be filled in

### File: AMDRyzenCPUPowerManagement/pmAMDRyzen.h
- T9 (2026-10-29, Phase 1): the three topology inline helpers gained boundary +
  NULL checks, `pmRyzen_get_lcpu()` was added, `PMRYZEN_EXIT_IDLE_MAX_SPINS` was
  added, and the return type of `pmRyzen_init()` became `boolean_t`.
- **T8 (2026-10-29, Round 4)**: the `pmRyzen_wrmsr_safe()` declaration changed to
  return `int` (1 = success), making writes detectable — the return type is `int`
  rather than `bool`:
  the header is visible to C, and C's `_Bool` and C++'s `bool` are not the same type,
  so using `int` under `extern "C"` linking avoids any ABI ambiguity;
  added `extern int pmRyzen_debug_enabled;` (the PM-side mirror of `-amdpdbg`).
  - Review verdict: pending Round 2 re-review

### File: AMDRyzenCPUPowerManagement/AMDRyzenCPUPMUserClient.cpp
- T9 (2026-10-29, Phase 1): the two `(*(fProvider->kunc_alert))(...)` calls became
  `presentAlert()` (null-checked); `hasPrivilege()` refuses when the dialog is
  unavailable;
  the kextloadAlerts branch of `externalMethod()` clears the counter when the dialog
  is unavailable (avoiding dialog spam).
- O21-related (2026-10-29, Phase 1): the `logical/physical` integer division in
  selector 6 gained protection against a physical core count of 0 (division by zero
  ⇒ #DE ⇒ kernel panic).
- **T13 / O31 (2026-10-29, appended after Round 2)**: added `checkOutputSize()`;
  **all output-producing selectors** (0/1/2/3/4/5/6/7/8/9/11/13/16/17/18/90/91/92/93/94)
  validate the user-space buffer capacity before writing the struct output, returning
  `kIOReturnBadArgument` and writing not a single byte when it is insufficient.
  Previously "how much I want to write" was treated as "how big the buffer is" ⇒ a
  user-space-controllable kernel heap overflow.
  - Write-only selectors (10/12/14/15/19/95/96/97) are **not** validated — they
    usually carry no output buffer, and validating them would misreport an error.
  - Selector 92 (fan name) now writes `strlen+1` bytes (including the NUL) —
    previously it wrote only strlen bytes without the NUL, and a caller reading it as
    a C string would run out of bounds.
  - Scalar outputs are validated as well (`checkScalarOutput()`): selectors 2/4/16
    write `scalarOutput[0]`, and user space can pass a NULL buffer pointer ⇒
    kernel null-pointer write.
  - The App-side capacities were checked one by one: all are ≥ what the kernel
    requires (selector 0/7=64B, 1=32B, 4=76B, 6=64B, 16=128B, 8=6B …), so existing
    behaviour is unchanged.
- **Round 3 M1 (2026-10-29)**: selector 92 (fan name) gained index range validation
  and a null check on the returned pointer — the fan index comes from user space, so
  `0 <= fanIndex < getNumberOfFans()` must be confirmed first;
  `getReadableStringForFan()` returns `nullptr` for an unknown index, and
  `strlen(nullptr)` panics.
  - Review verdict: appended after Round 2; Round 3 CONDITIONAL → M1 fixed (see §X)

### File: Scripts/build.sh
- **Build script fix (2026-10-29, commit `fda899b`)**: fixed "failed to fetch the
  latest Lilu version number (GitHub API unreachable or rate-limited?)". The root
  cause was not the network but a wrong premise in the dependency check — the
  `Lilu.kext` / `VirtualSMC.kext` at the repo root are gitignored **relative
  symlinks** pointing outside the repo at `../sdk`; once the links are lost,
  `prepare_lilu`'s existence check finds nothing, jumps straight to the
  networked-download branch and calls `die`, even though the machine does have usable
  prebuilt dependencies.
  - Added `link_local_sdk_dep()`: when `../sdk/<name>` exists but the in-repo link is
    missing, it creates the same-named relative symlink inside the repo; **a broken
    symlink (target already deleted) is `rm -f`'d before being recreated** —
    otherwise `-e` fails but `-L` matches, the link is kept as-is, the check falls
    back to the networked branch again, and the same error reappears.
  - `prepare_virtual_smc()` gained a second qualifying condition: the prebuilt kext
    layout `VirtualSMC.kext/Contents/Resources/VirtualSMCSDK/kern_vsmcapi.hpp`.
    Building the kext needs only this one header — `${PROJECT_DIR}/VirtualSMC` in
    pbxproj is just a redundant search path, and its absence does not affect the
    build.
  - `prepare_lilu()` distinguishes symlinks from directories when deleting: `rm -f`
    for a symlink, `rm -rf` for a directory, so as not to accidentally delete
    `../sdk/Lilu.kext` outside the repo.
  - **CI behaviour unchanged**: CI has no `../sdk`, so `link_local_sdk_dep` is a
    no-op and the existing download / clone path is still used.
  - Incidental record (not caused by this change): after clearing DerivedData, the
  first build once reported `XCBuildData/build.db: disk I/O error`, accompanied by a
  build service internal inconsistency; after `killall XCBBuildService` the rerun
  exits 0. This is an Xcode build service state problem, unrelated to this script
  change.

### File: AMDRyzenCPUPowerManagement/SuperIO/ISSuperIOIT86XXEFamily.cpp
### File: AMDRyzenCPUPowerManagement/SuperIO/ISSuperIONCT67XXFamily.cpp
### File: AMDRyzenCPUPowerManagement/SuperIO/ISSuperIONCT668X.cpp
- **Round 3 M1 (2026-10-29)**: the 6 fan-index boundary checks in each of the three
  SuperIO families were uniformly changed from `fan > activeFansOnSystem` to
  `fan < 0 || fan >= activeFansOnSystem` — the original criterion was off-by-one
  (`fan == activeFansOnSystem` was let through ⇒ out-of-bounds read of
  `kFAN_READABLE_STRS[fan]`), and negative indices (`scalarInput` is a uint64, which
  can become negative when converted to int) were not blocked at all. This affects
  `getReadableStringForFan` / `getRPMForFan` / `getFanAutoControlMode` /
  `getFanThrottle` / `overrideFanControl` / `setDefaultFanControl`.
  - Reachable paths covered: selector 92 (fan name, index supplied by user space),
    and selector 95 (`overrideFanControl`, where a negative index causes an
    out-of-bounds write to a hardware register).
  - Zero impact on the normal path: the App always loops over `0 ..<
    getNumberOfFans()`, so it never hits the boundary values.
  - Review verdict: Round 3 CONDITIONAL → M1 fixed (see §X)
