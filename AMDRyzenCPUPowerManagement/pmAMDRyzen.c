//
//  pmAMDRyzen.c
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach on 3/27/20.
//

#include "pmAMDRyzen.h"



x86_lcpu_t *pmRyzen_cpunum_to_lcpu[XNU_MAX_CPU];

void *pmRyzen_io_service_handle;

pmProcessor_t pmRyzen_cpus[XNU_MAX_CPU];
uint64_t pmRyzen_tsc_freq;
uint64_t pmRyzen_effective_timetsc;

uint32_t pmRyzen_num_phys;
uint32_t pmRyzen_num_logi;

uint64_t pmRyzen_exit_idle_c;
uint64_t pmRyzen_exit_idle_ipi_c;
uint64_t pmRyzen_exit_idle_false_c;

uint64_t pmRyzen_p_sdtsc;
uint64_t pmRyzen_p_sutsc;

uint32_t pmRyzen_hpcpus = 0;
uint32_t pmRyzen_pstatelimit;

void(*pmRyzen_pmUnRegister)(pmDispatch_t*) = 0;
void(*pmRyzen_cpu_NMI)(int) = 0;
void(*pmRyzen_NMI_enabled)(boolean_t) = 0;
void(*pmRyzen_cpu_IPI)(int) = 0;

// 0.7.6 (T8 / O26): Mirror of the -amdpdbg debug switch on the PM side.
// The provider synchronizes it over in start(); PM-side (C file) logs are only emitted while it is enabled.
int pmRyzen_debug_enabled = 0;


//kern_return_t       (*pmCPUStateInit)(void);
//void                (*cstateInit)(void);
//uint64_t            (*MachineIdle)(uint64_t maxIdleDuration);
//uint64_t            (*GetDeadline)(x86_lcpu_t *lcpu);
//uint64_t            (*SetDeadline)(x86_lcpu_t *lcpu, uint64_t);
//void                (*Deadline)(x86_lcpu_t *lcpu);
//boolean_t           (*exitIdle)(x86_lcpu_t *lcpu);
//void                (*markCPURunning)(x86_lcpu_t *lcpu);
//int                 (*pmCPUControl)(uint32_t cmd, void *datap);
//void                (*pmCPUHalt)(void);
//uint64_t            (*getMaxSnoop)(void);
//void                (*setMaxBusDelay)(uint64_t time);
//uint64_t            (*getMaxBusDelay)(void);
//void                (*setMaxIntDelay)(uint64_t time);
//uint64_t            (*getMaxIntDelay)(void);
//void                (*pmCPUSafeMode)(x86_lcpu_t *lcpu, uint32_t flags);
//void                (*pmTimerStateSave)(void);
//void                (*pmTimerStateRestore)(void);
//kern_return_t       (*exitHalt)(x86_lcpu_t *lcpu);
//kern_return_t       (*exitHaltToOff)(x86_lcpu_t *lcpu);
//void                (*markAllCPUsOff)(void);
//void                (*pmSetRunCount)(uint32_t count);
//boolean_t           (*pmIsCPUUnAvailable)(x86_lcpu_t *lcpu);
//int                 (*pmChooseCPU)(int startCPU, int endCPU, int preferredCPU);
//int                 (*pmIPIHandler)(void *state);
//void                (*pmThreadTellUrgency)(int urgency, uint64_t rt_period, uint64_t rt_deadline);
//void                (*pmActiveRTThreads)(boolean_t active);
//boolean_t           (*pmInterruptPrewakeApplicable)(void);
//void                (*pmThreadGoingOffCore)(thread_t old_thread, boolean_t transfer_load,
//                                              uint64_t last_dispatch, boolean_t thread_runnable);

pmDispatch_t pmRyzen_cpuFuncs = {
    .pmCPUStateInit = 0,
    .cstateInit = 0,
    .MachineIdle = &pmRyzen_machine_idle,
    .GetDeadline = 0,
    .SetDeadline = 0,
    .Deadline = 0,
#ifdef PMRYZEN_IDLE_MWAIT
    .exitIdle = &pmRyzen_exit_idle,
#else
    .exitIdle = 0,
#endif
    .markCPURunning = 0,
    .pmCPUControl = 0,
    .pmCPUHalt = 0,
    .getMaxSnoop = 0,
    .setMaxBusDelay = 0,
    .getMaxBusDelay = 0,
    .setMaxIntDelay = 0,
    .getMaxIntDelay = 0,
    .pmCPUSafeMode = 0,
    .pmTimerStateSave = 0,
    .pmTimerStateRestore = 0,
    .exitHalt = 0,
    .exitHaltToOff = 0,
    .markAllCPUsOff = 0,
    .pmSetRunCount = 0,
    .pmIsCPUUnAvailable = 0,
    .pmChooseCPU = &pmRyzen_choose_cpu,
    .pmIPIHandler = 0,
    .pmThreadTellUrgency = 0,
    .pmActiveRTThreads = 0,
    .pmInterruptPrewakeApplicable = 0,
    .pmThreadGoingOffCore = 0,
};

// 0.7.6 (FR-K13): Arguments of the all-CPU P1 write in pmRyzen_init_PState().
typedef struct {
    uint64_t p1new;
    volatile int failures;      // CPUs whose write failed (counted inside the rendezvous)
} pmRyzen_p1_write_args_t;

// 0.7.6 (FR-K13): Runs on every CPU with interrupts disabled -- no IOLog here; failures are
// counted and reported by the caller after the rendezvous.
static void pmRyzen_write_p1_on_cpu(void *arg){
    pmRyzen_p1_write_args_t *args = (pmRyzen_p1_write_args_t *)arg;
    if(!pmRyzen_wrmsr_safe(pmRyzen_io_service_handle, MSR_PSTATE_0 + 1, args->p1new))
        __atomic_fetch_add(&args->failures, 1, __ATOMIC_RELAXED);
}

void pmRyzen_init_PState(){
    uint64_t p0 = pmRyzen_rdmsr_safe(pmRyzen_io_service_handle, MSR_PSTATE_0);
    
    // 0.7.6 (Round 3 M3): The original expression `(p0 & 0xff) / ((p0 >> 8) & 0x1f)` is **integer division**,
    // so a zero denominator raises #DE directly => kernel panic (on the start path).
    // There are two sources of a zero denominator: pmRyzen_rdmsr_safe() returning 0 on a failed read; and the DfsId field itself being 0.
    // If no valid value can be read, abandon the firmware rewrite (degrade gracefully, not a crash).
    //
    // 0.7.6 (T8 / O13): DfsId is bits 13:8 (**6 bits**); the mask is changed from 0x1f to 0x3f,
    // to stay consistent with the rest of the repo (cpp's dumpPstate()) — the original 0x1f would
    // truncate bit 13, and the P0 frequency derived for DfsId >= 0x20 (and thus the P1 FID) would be wrong.
    uint64_t p0fid = p0 & 0xff;
    uint64_t p0dfs = (p0 >> 8) & 0x3f;
    if(p0dfs == 0 || p0fid == 0) return;
    
    uint64_t p1 = pmRyzen_rdmsr_safe(pmRyzen_io_service_handle, MSR_PSTATE_0 + 1);
    uint64_t p1dfs = (p1 >> 8) & 0x3f;
    // 0.7.6 (Round 3 M3): A DfsId of 0 for P1 yields p1fid = 0, and after the write-back the P1 frequency is 0
    // (which is worse than not rewriting). Abandon the rewrite here as well.
    if(p1dfs == 0) return;
    
    // P1 = 80 % of P0 (clock = Fid / DfsId * 200 MHz, as in dumpPstate()):
    //   p1fid = 0.8 * p0fid * p1dfs / p0dfs = 4 * p0fid * p1dfs / (5 * p0dfs)
    // 0.7.6 (FR-K13): Exact integer arithmetic. Upstream 0.7.2 divided Fid by DfsId in integers
    // first (Ryzen 9 6900HS: 0x84 / 8 = 16, so P0 = 3200 instead of 3300 MHz and P1 = 2560
    // instead of 2640 MHz); the float version (Round 3 M3) could still land a hair under a whole
    // number and truncate one FID step low. Largest product: 255 * 63 * 4, no overflow.
    uint64_t p1fid = (4 * p0fid * p1dfs) / (5 * p0dfs);
    // 0.7.6 (Round 3 M3): Range protection — FID is only 8 bits.
    if(p1fid > 0xffULL) p1fid = 0xffULL;
    // 0.7.6 (Round 4 M4): Guard rail for FID == 0 — writing it would make the P1 frequency become
    // 0/DfsId*200 = 0 MHz (worse than not rewriting). After O13 widened the DfsId mask to 6 bits,
    // p0dfs grows and p1fid shrinks, so the probability of hitting this is slightly higher
    // (constructible: p0fid=64, p0dfs=63, p1dfs=1 => trunc(0.8*64*1/63)=0).
    if(p1fid == 0) return;
    
    // bit63 = PstateEn (1 == enabled) — turns on the firmware's P-state table.
    uint64_t p1new = (p1 & ~0xFFULL) | p1fid | (1ULL << 63);
    
    // 0.7.6 (T8 / O26): The firmware P1 definition was originally rewritten with a bare wrmsr64 —
    // when a bare write fails there is no way to know, so the P1 definition could be corrupted unnoticed.
    // Switched to pmRyzen_wrmsr_safe (which goes through the provider's write_msr and can fail detectably).
    // Q2 decision (a): keep the rewrite, but add protection.
    //
    // 0.7.6 (Round 4 M2): "Detectable" is **conditional** — write_msr() falls back to a bare wrmsr64
    // and always reports success when _wrmsr_carefully is missing; under such a configuration the
    // failure branch below never triggers. The write itself happens on both paths.
    //
    // 0.7.6 (FR-K13): Write it on every CPU. The P-state definition MSRs exist per CPU (writePstate()
    // and the wake restore write all of them, as does ZenStates-Linux); this used to write only the
    // CPU that happened to run start(). The other CPUs kept the firmware P1 -- disabled on the
    // ASUS G14 2022 (6900HS) -- and the table the app shows is read on CPU 0, so the 2640 MHz step
    // showed up as disabled after every boot unless start() ran on CPU 0. The work loop's first
    // table read (initWorkLoop, after this) now sees the rewritten P1, and the wake restore keeps it.
    pmRyzen_p1_write_args_t args = { p1new, 0 };
    mp_rendezvous_no_intrs(&pmRyzen_write_p1_on_cpu, &args);
    if(args.failures != 0){
        IOLog("AMDCPUSupport::pmRyzen_init_PState WARN: failed to write MSR 0x%X on %d CPU(s), "
              "P1 definition may differ between CPUs\n", MSR_PSTATE_0 + 1, args.failures);
    }
    
    // 0.7.6 (T8 / O26): The values before and after the rewrite are printed under -amdpdbg —
    // rewriting the firmware definition at boot is an "invisible" action, so if something goes
    // wrong the only recourse is to retrace it through the logs.
    if(pmRyzen_debug_enabled){
        IOLog("AMDCPUSupport::pmRyzen_init_PState: P0 fid=%llu dfs=%llu (%llu MHz); "
              "P1 def 0x%llX -> 0x%llX (fid %llu -> %llu, %llu MHz), written on all CPUs\n",
              (unsigned long long)p0fid, (unsigned long long)p0dfs,
              (unsigned long long)(p0fid * 200 / p0dfs),
              (unsigned long long)p1, (unsigned long long)p1new,
              (unsigned long long)(p1 & 0xffULL), (unsigned long long)p1fid,
              (unsigned long long)(p1fid * 200 / p1dfs));
    }
}

// 0.7.6 (FR-K12): static inline, see the note on the helpers in pmAMDRyzen.h.
static inline void set_PState(pmProcessor_t *cpu, uint8_t state){
    if(pmRyzen_pstatelimit == 0) return;
    state = min(pmRyzen_pstatelimit, state);
    if(cpu->PState == state) return;
    
    boolean_t from_hpstate = !cpu->PState;
    
    pmRyzen_wrmsr_safe(pmRyzen_io_service_handle, MSR_PSTATE_CTL, state);
    cpu->PState = state;
    
    if(!state){
        __asm__ volatile("lock incq (%0)"::"r"(&pmRyzen_hpcpus):"memory");
    } else if(from_hpstate) {
        __asm__ volatile("lock decq (%0)"::"r"(&pmRyzen_hpcpus):"memory");
    }
}

void pmRyzen_doPState_reset(){
    uint32_t cn = cpu_number();
    // 0.7.6 (Round 3 M2): pmRyzen_cpus is a fixed-length array with XNU_MAX_CPU (64) entries.
    // When the logical CPU count exceeds the array length, cpu_number() goes out of bounds => an out-of-bounds write corrupts adjacent memory.
    // Such cores were never registered during topology traversal (they are likewise skipped at XNU_MAX_CPU), so skip them directly.
    if(cn >= XNU_MAX_CPU) return;
    pmProcessor_t *self = &pmRyzen_cpus[cn];
    self->PState = 8;
    set_PState(self, 0);
}

void pmRyzen_PState_reset(){
    pmRyzen_hpcpus = 0;
    if(pmRyzen_pstatelimit == 0) pmRyzen_pstatelimit = 1;
    mp_rendezvous_no_intrs(&pmRyzen_doPState_reset, NULL);
}

boolean_t pmRyzen_init(void *handle){
    
    pmRyzen_io_service_handle = handle;
    
    // 0.7.6: Must not dereference when a symbol is missing.
    //
    // _pmDispatch / _pmUnRegister missing => pmDispatch cannot be registered, so this kext's
    // PM capability as a whole is unavailable => initialization fails (the caller then makes start()
    // return false and the service is not published), instead of dereferencing a null pointer and
    // bringing the kernel down.
    //
    // _tscFreq missing => the time baseline in the idle callback (eff_timeacc / thresholds) is meaningless.
    // Use **graceful degradation** (not an initialization failure): see the description of the _tscFreq
    // branch below.
    //
    // A missing _i386_cpu_IPI only affects the stop path (sending an IPI to wake an idle CPU);
    // a null check with degradation at the call site is enough, there is no need to keep the whole
    // service from starting.
    if(!pmRyzen_symtable._pmDispatch || !pmRyzen_symtable._pmUnRegister){
        IOLog("AMDCPUSupport::pmRyzen_init WARN: _pmDispatch/_pmUnRegister missing, PM registration impossible\n");
        pmRyzen_num_phys = 0;
        pmRyzen_num_logi = 0;
        return false;
    }
    
    // _tscFreq missing => the time baseline in the idle callback (eff_timeacc / thresholds) is meaningless.
    // Rather than keeping the whole service from starting, degrade gracefully: pmRyzen_tsc_freq stays 0,
    // and pmRyzen_machine_idle() skips load-based automatic P-state scaling
    // (otherwise all thresholds would be 0 and the CPU would be pinned to P0, wasting power and generating heat).
    // Package-level power measurement is likewise degraded separately by the caller (AMDRyzenCPUPowerManagement.cpp).
    if(!pmRyzen_symtable._tscFreq){
        IOLog("AMDCPUSupport::pmRyzen_init WARN: _tscFreq missing, "
              "idle-based P-state scaling disabled\n");
        pmRyzen_tsc_freq = 0;
    }
    
    void **kernelDisp = pmRyzen_symtable._pmDispatch;
    pmRyzen_pmUnRegister = (void(*)(pmDispatch_t*))pmRyzen_symtable._pmUnRegister;
    pmRyzen_cpu_NMI = (void(*)(int))pmRyzen_symtable._cpu_NMI_interrupt;
    pmRyzen_NMI_enabled = (void(*)(boolean_t))pmRyzen_symtable._NMIPI_enable;
    // 0.7.6 (FR-K12): XNU declares 'void i386_cpu_IPI(int cpu)'; cast to the matching type.
    pmRyzen_cpu_IPI = (void(*)(int))pmRyzen_symtable._i386_cpu_IPI;
    if(pmRyzen_symtable._tscFreq){
        pmRyzen_tsc_freq = *((uint64_t*)pmRyzen_symtable._tscFreq);
    }
    
    
    
    pmCallBacks_t cb;
    if(*kernelDisp)(*pmRyzen_pmUnRegister)(*kernelDisp);
    pmKextRegister(PM_DISPATCH_VERSION, &pmRyzen_cpuFuncs, &cb);
//    pmKextRegister(PM_DISPATCH_VERSION, NULL, &cb);
    
    x86_pkg_t * pkg = cb.GetPkgRoot();
    int pkgCount = 0;
    
    pmRyzen_num_phys = 0;
    pmRyzen_num_logi = 0;
    pmRyzen_hpcpus = 0;
    // enables low power state by default
    pmRyzen_pstatelimit = PSTATE_LOW_POWER;
    
    while(pkg){
        pkgCount++;
        x86_core_t *core = pkg->cores;
        
        while (core) {
            x86_lcpu_t *lcpu = core->lcpus;
            // 0.7.6 (Round 2 F2): Only count physical cores where "at least one lcpu registered successfully".
            // The original code incremented pmRyzen_num_phys unconditionally, so on machines with more
            // than 64 logical CPUs num_phys could exceed num_logi (even exceed 64) — and userspace uses
            // it as the loop upper bound for effFreq_perCore, so it would read out of bounds and copy
            // adjacent memory to userspace.
            int coreRegistered = 0;
            
            while (lcpu) {
                // 0.7.6: Bounds check. cpu_num comes from the kernel topology and in theory never exceeds
                // XNU_MAX_CPU, but pmRyzen_cpunum_to_lcpu / pmRyzen_cpus are both
                // fixed-length arrays, and an out-of-bounds write would corrupt memory (and since these
                // helpers are called inside an all-core barrier, corrupting memory means a whole-machine deadlock).
                if(lcpu->cpu_num >= XNU_MAX_CPU){
                    IOLog("AMDCPUSupport::pmRyzen_init WARN: lcpu cpu_num %u out of range (max %u), skipped\n",
                          lcpu->cpu_num, (unsigned int)(XNU_MAX_CPU - 1));
                    lcpu = lcpu->next_in_core;
                    continue;
                }
                
                pmRyzen_num_logi++;
                coreRegistered = 1;
//                IOLog("LCPU: %u master:%u, primary:%u\n", lcpu->cpu_num, lcpu->master, lcpu->primary);
                
                pmRyzen_cpunum_to_lcpu[lcpu->cpu_num] = lcpu;
                pmProcessor_t *cpu = &pmRyzen_cpus[lcpu->cpu_num];
                cpu->lcpu = lcpu;
                cpu->stat_exit_idle = 0;
                cpu->arm_flag = 0;
                cpu->cpu_awake = 1;
                
                lcpu = lcpu->next_in_core;
            }
            
            if(coreRegistered) pmRyzen_num_phys++;
            
            core = core->next_in_pkg;
        }
        
        pkg = pkg->next;
    }
//    IOLog("pkg c %d\n", pkgCount);

    
    pmRyzen_effective_timetsc = ((double)pmRyzen_tsc_freq * EFF_INTERVAL);
    pmRyzen_p_sdtsc = (uint64_t)((double)pmRyzen_effective_timetsc * PSTATE_STEPDOWN_THRE);
    pmRyzen_p_sutsc = (uint64_t)((double)pmRyzen_effective_timetsc * PSTATE_STEPUP_THRE);
    
    pmRyzen_init_PState();
    pmRyzen_PState_reset();
    
    cb.initComplete();
    
    return true;
}

void pmRyzen_stop(){
    
    if(pmRyzen_pmUnRegister){
        (*pmRyzen_pmUnRegister)(&pmRyzen_cpuFuncs);
    }
    
    //Make sure all cores exited idle thread.
    //
    // 0.7.6: This loop could previously run forever.
    // In non-MWAIT builds pmRyzen_exit_idle() always returned true, so
    // while(exit_idle(...)) never exited — the kext stop path sent IPIs endlessly,
    // and the whole machine became unresponsive. Now exit_idle() returns according to
    // whether the CPU really woke up, and an iteration cap is added here as a backstop,
    // so it converges under any circumstances.
    for (int i = 0; i < pmRyzen_num_logi; i++) {
        if(i >= XNU_MAX_CPU) break;
        x86_lcpu_t *lcpu = pmRyzen_cpunum_to_lcpu[i];
        if(lcpu == NULL) continue;
        
        int spins = 0;
        while(pmRyzen_exit_idle(lcpu)){
            if(pmRyzen_cpu_IPI){
                (*pmRyzen_cpu_IPI)(i);
            }
            if(++spins >= PMRYZEN_EXIT_IDLE_MAX_SPINS){
                IOLog("AMDCPUSupport::pmRyzen_stop: CPU %d did not leave idle after %d attempts, giving up\n",
                      i, spins);
                break;
            }
        }
    }
}



float pmRyzen_avgload_pcpu(uint32_t cpu){
    float loadacc = 0;
    int num_lcpus = 0;
    
    // 0.7.6 (Round 2 F3): This used to dereference pmRyzen_cpunum_to_lcpu[cpu]->core directly,
    // and this function is reachable from userspace via selector 6 (the index is derived from logical/physical).
    // If cpu_num is not contiguous in the topology (there are gaps), hitting a gap is a NULL dereference
    // — a single userspace call would bring the kernel down. Now it goes through the helper with bounds/NULL checks.
    x86_lcpu_t *entry = pmRyzen_get_lcpu(cpu);
    if(entry == NULL || entry->core == NULL) return 0.0f;
    
    x86_lcpu_t *lcpu = entry->core->lcpus;
    while (lcpu) {
        if(lcpu->cpu_num < XNU_MAX_CPU){
            float idleAccd = (float)pmRyzen_cpus[lcpu->cpu_num].eff_idleaccd;
            float timeAccd = (float)pmRyzen_cpus[lcpu->cpu_num].eff_timeaccd;
            // 0.7.6: timeAccd may be 0 (the sampling window has not been reached yet), and the division would produce inf/NaN.
            if(timeAccd > 0)
                loadacc += 1 - idleAccd / timeAccd;
        }
        num_lcpus++;
        lcpu = lcpu->next_in_core;
    }
    
    return num_lcpus > 0 ? loadacc / (float)num_lcpus : 0.0f;
}


uint32_t pmRyzen_last_woken_cpu=0;
//uint32_t pmRyzen_last_idle_cpu=0;

// 0.7.6 (Round 3 M2): pmRyzen_cpus[] is a fixed-length array with XNU_MAX_CPU (64) entries.
// When the logical CPU count exceeds 64, cpu_number() goes out of bounds. Such cores are not registered
// during topology traversal (there is no point in per-core accounting), but the idle callback is still
// called by XNU for them — returning directly is not an option, since that would leave those cores
// spinning forever. Degraded approach: the state points at this static scratch struct, and the accounting
// is written into it (meaningless but harmless), while the idle wait proceeds as usual.
static pmProcessor_t pmRyzen_untracked_cpu;

uint64_t pmRyzen_machine_idle(uint64_t maxDur){

    uint32_t cn = cpu_number();
    bool tracked = (cn < XNU_MAX_CPU);
    pmProcessor_t *self = tracked ? &pmRyzen_cpus[cn] : &pmRyzen_untracked_cpu;
    
//    pmRyzen_last_idle_cpu = cn;
    
    __asm__ volatile("cli;");
    
    self->cpu_awake = 0;
    self->arm_flag = 0;
    
    uint64_t tscnow = rdtsc64();

    self->last_idle_tsc = tscnow;
//    self->last_running_time = self->last_idle_tsc - self->last_start_tsc;
    
#ifdef PMRYZEN_IDLE_MWAIT

    void* addr = &self->arm_flag;
    uint32_t ps_hint = 0x50;
    __asm__ volatile("wbinvd":::"memory");
    __asm__ volatile("mfence":::"memory");
    __asm__ volatile("clflushopt %0" : "+m" (*(volatile char *)&self->arm_flag));

    __asm__ volatile("mfence;"
                     "movq %0, %%rax;"
                     "xor %%edx, %%edx;"
                     "xor %%ecx, %%ecx;"
                     "monitor;"
                     "xorq %%rax, %%rax;"
                     "movl %1, %%eax;"
                     "movl $0x1, %%ecx;"
                     "mwait;"
                     :
                     : "r"(addr), "r"(ps_hint)
                     : "%ecx", "%edx", "%rax"
                     );
    
#elif PMRYZEN_IDLE_SIMPLE
    
    __asm__ volatile("sti;hlt;");
    
#elif PMRYZEN_IDLE_IO_CSTATE
    
    __asm__ volatile("sti;"
                     "inw $0xf2, %%ax;"
                     "cli;"
                     :::"%eax");
    
#endif

    
    self->cpu_awake = 1;
    if(!self->arm_flag)
        pmRyzen_exit_idle_false_c++;
    
    
    tscnow = rdtsc64();

    uint64_t tscela = tscnow - self->last_idle_tsc;
    self->eff_timeacc += tscnow - self->last_start_tsc;
    self->eff_idleacc += tscela;

    // 0.7.6: pmRyzen_tsc_freq == 0 means the _tscFreq symbol is missing and the time baseline is unavailable.
    // At that point pmRyzen_effective_timetsc / p_sutsc / p_sdtsc are all 0, so
    // entering this branch would always take the "step up" branch (rt > 0), pinning the CPU to P0.
    // Therefore load-based automatic P-state scaling is skipped here (degrade gracefully, not a crash).
    // 0.7.6 (Round 3 M2): Unregistered cores (tracked == false) do not take part in automatic scaling —
    // they share the same scratch struct, so their load history is meaningless.
    if(tracked && pmRyzen_tsc_freq > 0 && self->eff_timeacc > pmRyzen_effective_timetsc){
//        self->eff_load = 1 - (float)self->eff_idleacc / (float)self->eff_timeacc;
        uint64_t rt = self->eff_timeacc - self->eff_idleacc;
        
        //Avoid using xmm registers shared within same core.
        if(rt > pmRyzen_p_sutsc){
            if (self->PState > 0) {
                set_PState(self, self->PState-1);
            } else {
                set_PState(self, 0);
            }
            self->ll_count = 0;
        } else if(rt < pmRyzen_p_sdtsc){
            self->ll_count++;
            if(self->ll_count > PSTATE_STEPDOWN_TIME + pmRyzen_hpcpus * PSTATE_STEPDOWN_MP_GAIN){
                self->ll_count = 0;
                set_PState(self, self->PState+1);
            }
        }
        
//        self->eff_load = 1 - (float)self->eff_idleacc / (float)self->eff_timeacc;
        self->eff_idleaccd = self->eff_idleacc;
        self->eff_timeaccd = self->eff_timeacc;
        self->eff_timeacc = 0;
        self->eff_idleacc = 0;

        
//        if(self->eff_load > PSTATE_STEPUP_THRE){
//            set_PState(self, 0);
//            self->ll_count = 0;
//        } else if(self->eff_load < PSTATE_STEPDOWN_THRE){
//            self->ll_count++;
//            if(self->ll_count > PSTATE_STEPDOWN_TIME){
//                set_PState(self, self->PState+1);
//            }
//        }

    }

    self->last_start_tsc = tscnow;
    self->last_idle_length = tscela;
    
    // 0.7.6 (Round 3 M2): Only record registered cores, guaranteeing that pmRyzen_last_woken_cpu
    // is always < XNU_MAX_CPU (pmRyzen_choose_cpu() uses it to index pmRyzen_cpus[]).
    if(tracked) pmRyzen_last_woken_cpu = cn;
    return 0;
}

boolean_t pmRyzen_exit_idle(x86_lcpu_t *lcpu){
    
    // 0.7.6: Bounds check (pmRyzen_cpus is a fixed-length array).
    if(lcpu == NULL || lcpu->cpu_num >= XNU_MAX_CPU) return false;
    
    pmProcessor_t *target = &pmRyzen_cpus[lcpu->cpu_num];

    // Exit if cpu is already awake.
//    if(target->cpu_awake) return false;
    
//    pmRyzen_exit_idle_c++;
    
#ifdef PMRYZEN_IDLE_MWAIT
    uint64_t start_tsc = rdtsc64();
    do {
        target->arm_flag = 1;
        __asm__ volatile("pause;");
//        asm volatile("clflushopt %0" : "+m" (*(volatile char *)&target->arm_flag));
//        __asm__ volatile("mfence;");

        if(rdtsc64() - start_tsc > 0x6000){
            //If we still unable to wake up the processor, send an IPI.
            pmRyzen_exit_idle_ipi_c++;
            return true;
        }
    } while(!target->cpu_awake);
    
    return false;
    
#else
    target->arm_flag = 1;
//    pmRyzen_exit_idle_ipi_c++;
    
    // 0.7.6: In non-MWAIT builds there is no monitor/mwait, so the CPU can only leave the
    // idle state via a pending interrupt. This used to unconditionally return true — pmRyzen_stop()'s
    // while(exit_idle(...)) therefore spun forever (sending an IPI on every iteration),
    // hanging the whole machine on the kext stop path.
    // Now it returns according to whether the CPU really woke up: while still in idle it keeps
    // reporting true.
    if(target->cpu_awake){
        pmRyzen_exit_idle_false_c++;
        return false;
    }
    
    return true;
#endif
}

int pmRyzen_choose_cpu(int startCPU, int endCPU, int preferredCPU){
    
    //We only provide a hint as scheduler will make the final decision anyway.
  
//    return preferredCPU;
    
    // 0.7.6 (Round 3 M2): preferredCPU is passed in by XNU and may exceed the range of pmRyzen_cpus[]
    // (logical CPU count > 64) => an out-of-bounds read. pmRyzen_last_woken_cpu is the same.
    if(preferredCPU >= 0 && preferredCPU < XNU_MAX_CPU && pmRyzen_cpus[preferredCPU].cpu_awake)
        return preferredCPU;

    if(pmRyzen_last_woken_cpu < XNU_MAX_CPU && pmRyzen_cpus[pmRyzen_last_woken_cpu].cpu_awake)
        return pmRyzen_last_woken_cpu;
    
//    for(int i = startCPU; i < endCPU; i++){
//        if(i != pmRyzen_last_idle_cpu && pmRyzen_cpus[i].cpu_awake)
//            return i;
//    }
    
    return preferredCPU;
}

pmProcessor_t* pmRyzen_get_processor(uint32_t cpu){
    // 0.7.6 (Round 3 M2): Bounds check (pmRyzen_cpus is a fixed-length array).
    if(cpu >= XNU_MAX_CPU) return NULL;
    return &pmRyzen_cpus[cpu];
}
