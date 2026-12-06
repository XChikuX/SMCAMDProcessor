#include "AMDRyzenCPUPowerManagement.hpp"
#include <string.h>

OSDefineMetaClassAndStructors(AMDRyzenCPUPowerManagement, IOService);

#define TCTL_OFFSET_TABLE_LEN 6
static constexpr const struct tctl_offset tctl_offset_table[] = {
    { 0x17, "AMD Ryzen 5 1600X", 20 },
    { 0x17, "AMD Ryzen 7 1700X", 20 },
    { 0x17, "AMD Ryzen 7 1800X", 20 },
    { 0x17, "AMD Ryzen 7 2700X", 10 },
    { 0x17, "AMD Ryzen Threadripper 19", 27 }, /* 19{00,20,50}X */
    { 0x17, "AMD Ryzen Threadripper 29", 27 }, /* 29{20,50,70,90}[W]X */
};

bool ADDPR(debugEnabled) = false;
uint32_t ADDPR(debugPrintDelay) = 0;

// 0.7.6: Maximum number of **retries** for symbol lookup (excluding the first
// lookup => 21 lookups in total).
// It used to retry infinitely: once a symbol does not exist (a future macOS, a
// changed symbol table, a symbol being stripped), the kext would hang in init()
// forever and the service would never be published -- it looks like "some kext
// disappeared".
// 0.7.6 (Round 2 F5): tightened from "infinite retries (2 ms each)" to a bounded
// number.
// 0.7.6 (Round 3 m1): the original comment said "1 s per attempt => about 20 s
// upper bound", which did not match the implementation --
// the unit of this constant is **milliseconds**, so the actual total wait is
// only ~20 ms. Use 20 ms rather than 20 s here:
// _wrmsr_carefully is a symbol in the kernel's static symbol table; it either
// exists or it does not, and when it does not exist it will not "show up later",
// so waiting longer is pointless and only slows down boot
// (when a new macOS version drops this private symbol, every boot waits 20 s
// for nothing).
static constexpr uint32_t kSymbolLookupMaxAttempts = 20;
static constexpr uint32_t kSymbolLookupRetryDelayMs = 1;

// 0.7.6: Per-CPU retry budget for HWCR initialization (reset on every wake).
// Retries on the wake path must be bounded: an HWCR that permanently fails to
// read would otherwise be read+written over and over in the interrupt-disabled
// barrier of every tick, with no end to the exposure window.
static constexpr uint8_t PMRYZEN_HWCR_RETRY_BUDGET = 20;


extern "C"{
// 0.7.6 (T8 / O26): Returns 1 = write succeeded, 0 = failed.
// The return type is int rather than bool -- the header is C-visible, and C's
// _Bool and C++'s bool are not the same type, so under extern "C" linkage int
// is the only choice free of ABI ambiguity.
int pmRyzen_wrmsr_safe(void *handle, uint32_t addr, uint64_t value){
    return static_cast<AMDRyzenCPUPowerManagement*>(handle)->write_msr(addr, value) ? 1 : 0;
}

uint64_t pmRyzen_rdmsr_safe(void *handle, uint32_t addr){
    uint64_t v = 0;
    static_cast<AMDRyzenCPUPowerManagement*>(handle)->read_msr(addr, &v);
    return v;
}

pmRyzen_symtable_t pmRyzen_symtable={0};
// 0.7.6: pmRyzen_symtable_ready has been removed -- it was written but never
// read (the loop that waited for it was commented out long ago), and keeping it
// would only mislead the next person into thinking there is still a
// synchronization point.

}


bool AMDRyzenCPUPowerManagement::init(OSDictionary *dictionary){
//    strcpy((char*)kMODULE_VERSION, xStringify(MODULE_VERSION), (uint32_t)strlen(xStringify(MODULE_VERSION)));
    IOLog("AMDCPUSupport v%s, init\n", xStringify(MODULE_VERSION));
    
    IOLog("AMDCPUSupport::enter dlinking..\n");
    
    // 0.7.6: The lookup must be bounded. After the limit is reached we stop
    // waiting -- write_msr() has a bare wrmsr64 fallback path (see write_msr),
    // so the service can still be published as usual, it just loses the
    // "safe write" capability.
    uint32_t lookupAttempts = 0;
    
retry:
    find_mach_header_addr(getKernelVersion() >= KernelVersion::BigSur);
    pmRyzen_symtable._wrmsr_carefully = lookup_symbol("_wrmsr_carefully");
    
    if(!pmRyzen_symtable._wrmsr_carefully){
        // 0.7.6 (Round 2 F5): kextloadAlerts is incremented only once, on the
        // first failure.
        // Originally every retry round did ++, so the alert dialog the user sees
        // would read "Kext alert detected: 21"
        // -- a semantic distortion (that is not 21 alerts, it is one alert retried
        // many times).
        if(lookupAttempts == 0) kextloadAlerts++;
        if(lookupAttempts++ < kSymbolLookupMaxAttempts){
            IOSleep(kSymbolLookupRetryDelayMs);
            goto retry;
        }
        // 0.7.6 (Round 3 m1): The log prints both the actual number of lookups
        // and the retry limit --
        // the loop is "test first, then increment", so on exit
        // lookupAttempts = limit + 1; printing only one of the two numbers
        // would make the log not match the code.
        IOLog("AMDCPUSupport::init WARN: _wrmsr_carefully not found after %u attempt(s) "
              "(max retries %u), falling back to unsafe wrmsr64\n",
              lookupAttempts, kSymbolLookupMaxAttempts);
    }
    
    
    pmRyzen_symtable._KUNCUserNotificationDisplayAlert = lookup_symbol("_KUNCUserNotificationDisplayAlert");
    pmRyzen_symtable._cpu_to_processor = lookup_symbol("_cpu_to_processor");
    pmRyzen_symtable._tscFreq = lookup_symbol("_tscFreq");
    pmRyzen_symtable._pmDispatch = lookup_symbol("_pmDispatch");
    pmRyzen_symtable._pmUnRegister = lookup_symbol("_pmUnRegister");
    pmRyzen_symtable._cpu_NMI_interrupt = lookup_symbol("_cpu_NMI_interrupt");
    pmRyzen_symtable._NMIPI_enable = lookup_symbol("_NMIPI_enable");
    pmRyzen_symtable._i386_cpu_IPI = lookup_symbol("_i386_cpu_IPI");
    IOLog("AMDCPUSupport::enter link finished.\n");
    return IOService::init(dictionary);
}

void AMDRyzenCPUPowerManagement::free(){
    IOService::free();
}


bool AMDRyzenCPUPowerManagement::getPCIService(){
    
    
    OSDictionary *matching_dict = serviceMatching("IOPCIDevice");
    if(!matching_dict){
        IOLog("AMDCPUSupport::getPCIService: serviceMatching unable to generate matching dictonary.\n");
        return false;
    }
    
    //Wait for PCI services to init.
    waitForMatchingService(matching_dict);
    
    OSIterator *service_iter = getMatchingServices(matching_dict);
    IOPCIDevice *service = 0;
    
    if(!service_iter){
        IOLog("AMDCPUSupport::getPCIService: unable to find a matching IOPCIDevice.\n");
        return false;
    }
    
    while (true){
        OSObject *obj = service_iter->getNextObject();
        if(!obj) break;
        
        service = OSDynamicCast(IOPCIDevice, obj);
        break;
    }
    
    if(!service){
        IOLog("AMDCPUSupport::getPCIService: unable to get IOPCIDevice on host system.\n");
        return false;
    }
    
    IOLog("AMDCPUSupport::getPCIService: succeed!\n");
    fIOPCIDevice = service;
    
    return true;
}

// Forward declarations: the work-loop wake path below needs the snapshot
// validity helpers before their definitions further down the file.
static bool pstateDefinitionValid(uint64_t def);
static bool pstateTableHasValidEntry(const uint64_t *table);

void AMDRyzenCPUPowerManagement::initWorkLoop() {
    IOLog("AMDCPUSupport::startWorkLoop setting up timer");
    
    timerEvent_main = IOTimerEventSource::timerEventSource(this, [](OSObject *object, IOTimerEventSource *sender) {
        AMDRyzenCPUPowerManagement *provider = OSDynamicCast(AMDRyzenCPUPowerManagement, object);

        if(provider->wakePstateVerifyPending){
            provider->wakePstateVerifyPending = false;
            if(provider->verifyWakePstate()){
                if(ADDPR(debugEnabled)) IOLog("AMDCPUSupport::wake P-state delayed verification passed\n");
            } else {
                if(ADDPR(debugEnabled)) IOLog("AMDCPUSupport::wake P-state delayed verification failed, restoring again\n");
                provider->wakePstateRestorePending = true;
            }
        }

        if(provider->wakePstateRestorePending){
            if(!pstateTableHasValidEntry(provider->sleepState.pstate)){
                // Nothing restorable in the snapshot (e.g. the boot-time dump
                // failed and the cache never held a valid table). Burning the
                // retry budget here would only emit a false failure warning.
                provider->wakePstateRestorePending = false;
                if(ADDPR(debugEnabled))
                    IOLog("AMDCPUSupport::wake P-state snapshot has no valid entry, skipping restore\n");
            } else if(provider->wakePstateRetryLeft == 0){
                provider->wakePstateRestorePending = false;
                IOLog("AMDCPUSupport::wake P-state restore failed after all retries, keeping last-good table\n");
            } else {
                provider->wakePstateRetryLeft--;
                if(provider->restoreWakeState() && provider->verifyWakePstate()){
                    provider->wakePstateRestorePending = false;
                    provider->wakePstateVerifyPending = true;
                    if(ADDPR(debugEnabled)) IOLog("AMDCPUSupport::wake P-state immediate verification passed\n");
                } else {
                    if(ADDPR(debugEnabled)) IOLog("AMDCPUSupport::wake P-state restore attempt failed, retries left %u\n",
                                                  provider->wakePstateRetryLeft);
                }
                provider->timerEvent_main->setTimeoutMS(50);
                return;
            }
        }

        //Run initialization
        if(!provider->serviceInitialized){
            IOLog("AMDCPUSupport::startWorkLoop initialize service");
            
            //Disable interrupts and sync all processor cores.
            mp_rendezvous_no_intrs([](void *obj) {
                auto provider = static_cast<AMDRyzenCPUPowerManagement*>(obj);
                
                provider->write_msr(kMSR_CSTATE_ADDR, 0xf0);
                
//                uint64_t val = 0;
//                provider->read_msr(0xC0010292, &val);
//                provider->write_msr(0xC0010292, val | ((uint64_t)1 << 32));
//
//                provider->read_msr(0xC0010296, &val);
//                provider->write_msr(0xC0010296, val | (1 << 22) | (1 << 14) | (1 << 6));

                uint32_t cpu_num = cpu_number();

                // 0.7.6 (Round 2 F1): On machines with more than 64 logical
                // cores, cpu_number() can be >= CPUInfo::MaxCpus, while all the
                // per-CPU arrays below are fixed-size 64-entry arrays. Using it
                // directly as an index is an out-of-bounds write -- and it
                // happens inside the all-core interrupt-disabled barrier (memory
                // corruption + whole-machine deadlock). Out-of-bounds cores are
                // skipped.
                if(cpu_num >= CPUInfo::MaxCpus) return;

                uint64_t hwConfig;
                // Never panic here: this block re-runs on every wake from sleep.
                // A failed read — or a failed write — is remembered per CPU and
                // retried by the regular timer tick below, so the init is not
                // lost for this wake cycle.
                //
                // 0.7.6: Reset this CPU's retry budget on every wake -- the number
                // of retries on the wake path must be bounded, otherwise a single
                // permanent read failure would do one read + one write over and
                // over in the interrupt-disabled barrier of every tick (50-1200
                // ms), forever.
                provider->hwcrInitRetryLeft[cpu_num] = PMRYZEN_HWCR_RETRY_BUDGET;
                
                if(provider->read_msr(kMSR_HWCR, &hwConfig)){
                    hwConfig |= (1 << 30);
                    provider->hwcrInitPending[cpu_num] = !provider->write_msr(kMSR_HWCR, hwConfig);
                } else {
                    provider->hwcrInitPending[cpu_num] = true;
                }


                //Read PStateDef generated by EFI.
                if(pmRyzen_cpu_is_master(cpu_num)){
                    provider->pstateDumpRetryLeft = 20;
                    if(provider->wakePstateSkipInitDump){
                        provider->pstateDumpPending = false;
                    } else {
                        provider->pstateDumpPending = !provider->dumpPstate(nullptr, false);
                    }
                }


                if(!pmRyzen_cpu_primary_in_core(cpu_num)) return;
                uint32_t physicalRaw = pmRyzen_cpu_phys_num(cpu_num);
                // 0.7.6 (Round 2 F1): The physical core index can likewise exceed
                // the fixed-size arrays
                // (on machines with >64 physical cores, pcore_num can reach 255).
                if(physicalRaw >= CPUInfo::MaxCpus) return;
                uint8_t physical = (uint8_t)physicalRaw;


                //Init performance frequency counter.
                uint64_t APERF, MPERF;
                if(provider->read_msr(kMSR_APERF, &APERF) && provider->read_msr(kMSR_MPERF, &MPERF)){
                    provider->lastAPERF_perCore[physical] = APERF;
                    provider->lastMPERF_perCore[physical] = MPERF;
                    provider->freqCountersSeeded[physical] = true;
                }

            }, provider);
            
            // 0.7.5: post-wake HWCR snapshot for drift monitoring.
            // Deliberately done OUTSIDE the mp_rendezvous_no_intrs barrier:
            // IOLog takes the console/os_log global lock, and XNU asserts
            // "IOLog called with interrupts disabled" — inside that barrier
            // every CPU runs with interrupts disabled.
            if (ADDPR(debugEnabled)) {
                uint64_t hwcr = 0;
                if (provider->read_msr(kMSR_HWCR, &hwcr)) {
                    IOLog("AMDCPUSupport::init post-wake HWCR=0x%llx CpbDis=%u\n",
                          hwcr, (unsigned int)((hwcr >> 25) & 1U));
                }
                uint32_t pending = 0;
                for (uint32_t i = 0; i < CPUInfo::MaxCpus; i++) {
                    if (provider->hwcrInitPending[i]) pending++;
                }
                if (pending > 0) {
                    IOLog("AMDCPUSupport::init HWCR init pending on %u CPU(s), will retry\n", pending);
                }
            }
            
            //Make all cores P0 state by default only during the initial boot.
            if(!provider->wakePstateSkipInitDump) provider->PStateCtl = 0;
            
            provider->serviceInitialized = true;
            // The skip flag only describes THIS init pass (wake: do not
            // re-dump the table or reset PStateCtl). Clear it so a future
            // re-initialization that is not a wake still dumps normally.
            provider->wakePstateSkipInitDump = false;
            provider->timerEvent_main->setTimeoutMS(1);
            return;
        }
        
        
        mp_rendezvous_no_intrs([](void *obj) {
            auto provider = static_cast<AMDRyzenCPUPowerManagement*>(obj);
            uint32_t cpu_num = cpu_number();

            // 0.7.6 (Round 2 F1): The per-CPU arrays are fixed-size 64-entry
            // arrays, and on machines with >64 logical cores cpu_number() can go
            // out of bounds -- out-of-bounds cores are skipped.
            if(cpu_num >= CPUInfo::MaxCpus) return;

            // 0.7.5: retry the HWCR init on CPUs where the read or write
            // failed before. Every CPU only touches its own slot, so there is
            // no cross-CPU race. The master CPU also retries a failed P-state
            // table dump so a transient read failure is not silently final.
            //
            // 0.7.6: The retry count is now bounded (one budget per CPU, reset
            // on wake).
            // It used to be unbounded: an HWCR that permanently fails to read
            // would make every tick do one read + one write inside the
            // interrupt-disabled barrier, forever.
            if(provider->hwcrInitPending[cpu_num]){
                if(provider->hwcrInitRetryLeft[cpu_num] > 0){
                    provider->hwcrInitRetryLeft[cpu_num]--;
                    uint64_t hwConfig;
                    if(provider->read_msr(kMSR_HWCR, &hwConfig)){
                        hwConfig |= (1 << 30);
                        if(provider->write_msr(kMSR_HWCR, hwConfig))
                            provider->hwcrInitPending[cpu_num] = false;
                    }
                }
            }

            if(provider->pstateDumpPending && pmRyzen_cpu_is_master(cpu_num)){
                // Bounded: every rdmsr takes cpu_lock inside the barrier, so
                // a permanently unreadable P-state MSR must not retry every
                // tick forever. The budget is refilled on wake re-init and
                // on explicit user writePstate().
                if(provider->pstateDumpRetryLeft > 0){
                    provider->pstateDumpRetryLeft--;
                    provider->pstateDumpPending = !provider->dumpPstate(nullptr, false);
                    // 0.7.6: No IOLog inside the barrier -- IOLog takes the global
                    // log lock, and here every core has interrupts disabled (XNU
                    // also asserts
                    // "IOLog called with interrupts disabled").
                    // Only the flag is set here; the caller outside the barrier
                    // does the printing.
                    if(provider->pstateDumpPending && provider->pstateDumpRetryLeft == 0)
                        provider->pstateDumpRetryExhausted = true;
                }
            }

            provider->updateInstructionDelta(cpu_num);

            // Ignore hyper-threaded cores
            if(!pmRyzen_cpu_primary_in_core(cpu_num)) return;
            uint32_t physicalRaw = pmRyzen_cpu_phys_num(cpu_num);
            // 0.7.6 (Round 2 F1): Clamp the physical core index (as above).
            if(physicalRaw >= CPUInfo::MaxCpus) return;
            uint8_t physical = (uint8_t)physicalRaw;


            provider->calculateEffectiveFrequency(physical);

        }, provider);
        
        // 0.7.6: The reporting point outside the barrier. Inside the barrier
        // every core has interrupts disabled and IOLog takes the global log lock
        // (XNU also asserts "IOLog called with interrupts disabled"), so the
        // "retries exhausted" message must be printed here, not inside the
        // barrier.
        if(provider->pstateDumpRetryExhausted){
            provider->pstateDumpRetryExhausted = false;
            if (ADDPR(debugEnabled))
                IOLog("AMDCPUSupport::initWorkLoop: P-state dump retries exhausted, keeping last-good table\n");
        }
        
        //Read stats from package.
        provider->updatePackageTemp();
        provider->updatePackageEnergy();
        

        
        uint32_t now = uint32_t(getCurrentTimeNs() / 1000000); //ms
        uint32_t newInt = max(now - provider->timeOfLastMissedRequest,
                              provider->estimatedRequestTimeInterval);

        provider->actualUpdateTimeInterval = now - provider->timeOfLastUpdate;
        provider->timeOfLastUpdate = now;
        provider->updateTimeInterval = min(1200, max(50, newInt));
        
        provider->timerEvent_main->setTimeoutMS(provider->updateTimeInterval);

//        IOLog("fpp %d %d %.4f.\n", HF_TEMP_SAMPLE_FREQ, HF_TEMP_SAMPLE_PERIOD, (float)HF_TEMP_SAMPLE_REP);
        
    });
    
//    tempSamplePeriod = (int)((1.0f / (float)HF_TEMP_SAMPLE_FREQ) * 1000);
    float fillT = getPackageTemp();
    tempNextSample = 0;
    for (int i = 0; i < HF_TEMP_SAMPLE_LEN; i++) tempSamples[i] = fillT;
    
    timerEvent_tempe = IOTimerEventSource::timerEventSource(this, [](OSObject *object, IOTimerEventSource *sender) {
        AMDRyzenCPUPowerManagement *provider = OSDynamicCast(AMDRyzenCPUPowerManagement, object);
        
        int next_samp = provider->tempNextSample;
        float t = provider->getPackageTemp();
        provider->tempSamples[next_samp] = t;
        provider->tempNextSample = (next_samp + 1) % HF_TEMP_SAMPLE_LEN;
        
        sender->setTimeoutMS(HF_TEMP_SAMPLE_PERIOD);
    });
    
    registerService();
    
    lastUpdateTime = getCurrentTimeNs();
    pwrLastTSC = rdtsc64();
    // 0.7.6 (T8 / Round 4 M1): Seed the energy baseline.
    // lastUpdateEnergyValue was never seeded before => on the first sample
    // delta = the entire RAPL counter (accumulated since boot), while the
    // denominator is only ~50 ms => the first power reading after boot is a
    // false spike of thousands of watts. This spike shows up directly on the
    // first line of the -amdpdbg dual-value comparison log (polluting the
    // one-week comparison planned for Q1), and it is also read by the App and
    // VirtualSMC for one sampling period.
    // Reuse the mechanism already introduced by O24: the first sample only
    // establishes the baseline and produces no reading.
    pwrNeedRebaseline = true;
    workLoop->addEventSource(timerEvent_main);
    workLoop->addEventSource(timerEvent_tempe);
    timerEvent_main->setTimeoutMS(1);
    timerEvent_tempe->setTimeoutMS(HF_TEMP_SAMPLE_PERIOD);
}

void AMDRyzenCPUPowerManagement::stopWorkLoop() {
//    IOLog("AMDCPUSupport::startWorkLoop stopping timer");

    
    workLoop->disableAllEventSources();
    serviceInitialized = false;
}

void AMDRyzenCPUPowerManagement::resumeWorkLoop() {
    workLoop->enableAllEventSources();
}

bool AMDRyzenCPUPowerManagement::start(IOService *provider){
    
    bool success = IOService::start(provider);
    if(!success){
        IOLog("AMDCPUSupport::start failed to start. :(\n");
        return false;
    }
    
    disablePrivilegeCheck = checkKernelArgument("-amdpnopchk");
    
    uint32_t cpuid_eax = 0;
    uint32_t cpuid_ebx = 0;
    uint32_t cpuid_ecx = 0;
    uint32_t cpuid_edx = 0;
    CPUInfo::getCpuid(0, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    IOLog("AMDCPUSupport::start got CPUID: %X %X %X %X\n", cpuid_eax, cpuid_ebx, cpuid_ecx, cpuid_edx);
    
    if(cpuid_ebx != CPUInfo::signature_AMD_ebx
       || cpuid_ecx != CPUInfo::signature_AMD_ecx
       || cpuid_edx != CPUInfo::signature_AMD_edx){
        IOLog("AMDCPUSupport::start no AMD signature detected, failing..\n");
        
        return false;
    }
    
    CPUInfo::getCpuid(1, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    cpuFamily = ((cpuid_eax >> 20) & 0xff) + ((cpuid_eax >> 8) & 0xf);
    cpuModel = ((cpuid_eax >> 16) & 0xf) + ((cpuid_eax >> 4) & 0xf);
    
    //Only 17h Family are supported offically by now.
    // EDIT: add check bypass for 19h Zen 3 processors
    cpuSupportedByCurrentVersion = (cpuFamily == 0x17 || cpuFamily == 0x19)? 1 : 0;
    IOLog("AMDCPUSupport::start Family %02Xh, Model %02Xh\n", cpuFamily, cpuModel);
    
    CPUInfo::getCpuid(0x80000005, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    // 0.7.6: Copy-paste error fix. CPUID Fn80000005: ECX[31:24] = L1 data cache
    // per-core capacity (KB), EDX[31:24] = L1 instruction cache per-core capacity
    // (KB). The original added ECX twice (data cache doubled, instruction cache
    // lost), so the L1 capacity in the boot log was wrong.
    cpuCacheL1_perCore = (cpuid_ecx >> 24) + (cpuid_edx >> 24);
    
    
    CPUInfo::getCpuid(0x80000006, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    cpuCacheL2_perCore = (cpuid_ecx >> 16);
    cpuCacheL3 = (cpuid_edx >> 18) * 512;
    IOLog("AMDCPUSupport::start L1: %u, L2: %u, L3: %u\n",
          cpuCacheL1_perCore, cpuCacheL2_perCore, cpuCacheL3);
    
    
    CPUInfo::getCpuid(0x80000007, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    cpbSupported = (cpuid_edx >> 9) & 0x1;

    
    CPUInfo::getCpuid(0x00000005, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    IOLog("AMDCPUSupport::start CPUID MWait: %X %X %X %X\n", cpuid_eax, cpuid_ebx, cpuid_ecx, cpuid_edx);
    
    uint32_t nameString[12]{};
    CPUInfo::getCpuid(0x80000002, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    nameString[0] = cpuid_eax; nameString[1] = cpuid_ebx; nameString[2] = cpuid_ecx; nameString[3] = cpuid_edx;
    CPUInfo::getCpuid(0x80000003, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    nameString[4] = cpuid_eax; nameString[5] = cpuid_ebx; nameString[6] = cpuid_ecx; nameString[7] = cpuid_edx;
    CPUInfo::getCpuid(0x80000004, 0, &cpuid_eax, &cpuid_ebx, &cpuid_ecx, &cpuid_edx);
    nameString[8] = cpuid_eax; nameString[9] = cpuid_ebx; nameString[10] = cpuid_ecx; nameString[11] = cpuid_edx;
    
    IOLog("AMDCPUSupport::start Processor: %s))\n", (char*)nameString);
    
    //Check tctl temperature offset
    for(int i = 0; i < TCTL_OFFSET_TABLE_LEN; i++){
        const TempOffset *to = tctl_offset_table + i;
        if(cpuFamily == to->model && strstr((char*)nameString, to->id)){
            
            tempOffset = (float)to->offset;
            break;
        }
    }
    
    uint64_t rapl = 0;
    // 0.7.6 (Round 2 P2): It used to be panic() -- a kernel panic on the start()
    // path.
    // This conflicts with the "missing means degrade gracefully" principle: being
    // unable to read the RAPL unit only affects the package-level power reading
    // and should not take the whole machine down. Degrade gracefully to "power
    // measurement unavailable" (updatePackageEnergy is skipped).
    if(!read_msr(kMSR_RAPL_PWR_UNIT, &rapl)){
        IOLog("AMDCPUSupport::start WARN: unable to read power unit, "
              "package power measurement disabled\n");
        raplValid = false;
    } else {
        raplValid = true;
    }
    
    // Bit layout of AMD MSRC001_0299 (RAPL Power Unit):
    //   TU [19:16] / ESU [12:8] / PU [3:0]
    // The masks below match that layout (ESU 5 bits, TU 4 bits).
    pwrTimeUnit = pow((double)0.5, (double)((rapl >> 16) & 0xf));
    pwrEnergyUnit = pow((double)0.5, (double)((rapl >> 8) & 0x1f));
//    IOLog("a %lld\n", (long long)(pwrTimeUnit * 10000000000));
//    IOLog("b %lld\n", (long long)(pwrEnergyUnit * 10000000000));
    
    fetchOEMBaseBoardInfo();
    
//    if(!CPUInfo::getCpuTopology(cpuTopology)){
//        IOLog("AMDCPUSupport::start unable to get CPU Topology.\n");
//    }
//    IOLog("AMDCPUSupport::start got %hhu CPU(s): Physical Count: %hhu, Logical Count %hhu.\n",
//          cpuTopology.packageCount, cpuTopology.totalPhysical(), cpuTopology.totalLogical());
//
//    totalNumberOfPhysicalCores = cpuTopology.totalPhysical();
//    totalNumberOfLogicalCores = cpuTopology.totalLogical();
    
    
    IOLog("AMDCPUSupport::start trying to init PCI service...\n");
    if(!getPCIService()){
        IOLog("AMDCPUSupport::start no PCI support found, failing...\n");
        return false;
    }
    
// 0.7.6: There used to be a dead loop here waiting for pmRyzen_symtable_ready.
// That variable was written but never read (the code waiting for it was
// commented out long ago), so it was removed together with the cleanup.
    
    void *safe_wrmsr = pmRyzen_symtable._wrmsr_carefully;
    if(!safe_wrmsr){
        IOLog("AMDCPUSupport::start WARN: Can't find _wrmsr_carefully, proceeding with unsafe wrmsr\n");
    } else {
        wrmsr_carefully = (int(*)(uint32_t,uint32_t,uint32_t)) safe_wrmsr;
    }

    void *_kunc_alert = pmRyzen_symtable._KUNCUserNotificationDisplayAlert;
    IOLog("kunc_alert %p\n", kunc_alert);
    if(!_kunc_alert){
        IOLog("AMDCPUSupport::start WARN: Can't find _KUNCUserNotificationDisplayAlert.\n");
    } else {
        kunc_alert =
        (kern_return_t(*)(int,unsigned,const char*,const char*,const char*,
        const char*,const char*,const char*,const char*,const char*,unsigned*))_kunc_alert;
    }

    cpu_to_processor = (processor_t(*)(int))pmRyzen_symtable._cpu_to_processor;
    if(!pmRyzen_symtable._cpu_to_processor){
        IOLog("AMDCPUSupport::start WARN: Can't find _cpu_to_processor\n");
    }

    // 0.7.6: _tscFreq is a pointer to a kernel variable. Dereferencing it
    // directly when the symbol is missing would crash the kernel during boot
    // (a NULL pointer dereference in start()).
    // When it is missing, keep the default value and disable the
    // package-level power measurement that depends on it.
    // 0.7.6 (Round 4 M5): **A symbol existing does not mean its value is
    // valid** -- when xnuTSCFreq == 0 the seconds in updatePackageEnergy()
    // would be +inf, and dividing gives 0 W (silent distortion).
    // Treat an invalid value as "frequency unavailable".
    if(pmRyzen_symtable._tscFreq){
        xnuTSCFreq = *((uint64_t*)pmRyzen_symtable._tscFreq);
        tscFreqValid = (xnuTSCFreq > 0);
        if(!tscFreqValid)
            IOLog("AMDCPUSupport::start WARN: _tscFreq is 0, package power measurement disabled\n");
    } else {
        IOLog("AMDCPUSupport::start WARN: Can't find _tscFreq, package power measurement disabled\n");
    }

    // 0.7.6 (T8 / O26): Sync the -amdpdbg switch to the PM side (the C file
    // cannot reach the provider's ADDPR(debugEnabled)). It must happen before
    // pmRyzen_init() --
    // the logging defined by rewriting the firmware P1 at boot is gated by it.
    pmRyzen_debug_enabled = ADDPR(debugEnabled) ? 1 : 0;

    // 0.7.6: The service must not be published when pmRyzen_init() fails (PM
    // related symbols are missing):
    // publishing it with 0 physical cores makes the userspace logical/physical
    // division crash the kernel directly (integer division by zero). Here start()
    // fails instead, and the App reports that the kext is not loaded.
    if(!pmRyzen_init(this)){
        IOLog("AMDCPUSupport::start failed: PM registration unavailable\n");
        return false;
    }
    
    totalNumberOfLogicalCores = pmRyzen_num_logi;
    totalNumberOfPhysicalCores = pmRyzen_num_phys;
    
    if(totalNumberOfPhysicalCores == 0 || totalNumberOfLogicalCores == 0
       || totalNumberOfPhysicalCores > CPUInfo::MaxCpus){
        IOLog("AMDCPUSupport::start failed: bad CPU topology (%u physical / %u logical)\n",
              totalNumberOfPhysicalCores, totalNumberOfLogicalCores);
        // 0.7.6 (Round 2 F7): pmRyzen_init() has already registered pmDispatch at
        // this point.
        // Returning false directly would leave a stale pmRyzen_machine_idle
        // callback on the XNU side (pointing at a half-initialized object whose
        // pmRyzen_cpus[] is all zeros) => unregister it explicitly.
        pmRyzen_stop();
        return false;
    }

    IOLog("AMDCPUSupport::start, Physical Count: %u, Logical Count %u.\n",
              totalNumberOfPhysicalCores, totalNumberOfLogicalCores);

    workLoop = IOWorkLoop::workLoop();
    initWorkLoop();

	// Whether to disable CPB at init time
    uint8_t customValue = 0;
    OSNumber *arg;
    arg = OSDynamicCast(OSNumber, getProperty("CPBStatus"));
    if(arg==NULL){
        customValue = 0;
    } else {
        customValue = arg->unsigned8BitValue();
    }
    // sleepState.cpb caches the DESIRED CPB state (what the wake path should
    // (re)apply), not necessarily the current hardware state: if the
    // setCPBState() write below fails, restoreWakeState() retries applying
    // this value on the next wake.
    sleepState.cpb = customValue>=1;
    // What is actually used here is not the frequency value but the index into
    // the pstate list
    arg = OSDynamicCast(OSNumber, getProperty("SpeedID"));
    if(arg==NULL){
        customValue = 0;
    } else {
        customValue = arg->unsigned8BitValue();
    }

    PMinit();
    provider->joinPMtree(this);
    registerPowerDriver(this, powerStates, kNrOfPowerStates);
  
    // A custom frequency has been set and cpb has been disabled
    if(!sleepState.cpb) {
        if(!setCPBState(sleepState.cpb) && ADDPR(debugEnabled))
            IOLog("AMDCPUSupport::start: failed to apply CPBStatus property\n");
        if(customValue>0) {
            setPMPStateLimit(0);
            sleepState.PStateCtl = customValue;
            applyPowerControl(sleepState.PStateCtl);
        } else {
            setPMPStateLimit(1);
        }
    }
    
    return success;
}

void AMDRyzenCPUPowerManagement::stop(IOService *provider){
    pmRyzen_stop();
    
    IOLog("AMDCPUSupport stopped\n");
    
    stopWorkLoop();
    timerEvent_main->cancelTimeout();
    workLoop->removeEventSource(timerEvent_main);
    timerEvent_main->release();
    
    if(superIO){
        for (int i = 0; i < superIO->getNumberOfFans(); i++) {
            superIO->setDefaultFanControl(i);
        }

        delete superIO;
    }

    PMstop();

    IOService::stop(provider);

}

IOReturn AMDRyzenCPUPowerManagement::setPowerState(unsigned long powerStateOrdinal, IOService* provider) {
    if (0 == powerStateOrdinal) {
        // Going to sleep.
        // 0.7.5: do NOT call IOLog here at all — even guarded by
        // ADDPR(debugEnabled), IOLog takes the console output lock,
        // which is a different ticket spinlock from the one that
        // panicked on 2026-08-26 (cpu_lock) but is still a hot global
        // lock while PM is driving 16 CPUs into sleep. Keep the path
        // fully lock-free; rely on `-amdpdbg` logs emitted from the
        // WorkLoop for any forensic trace of sleep/wake.
        sleepState.sleep = true;
        // 0.7.5: removed `getCPBState()` and `dumpPstate()` from the sleep
        // path. Both called `rdmsr_carefully` -> `cpu_lock` while PM was
        // concurrently taking it on other CPUs to drive sleep, causing the
        // ticket spinlock panic on 2026-08-26.
        //
        // sleepState.cpb is kept in sync by setCPBState() on every explicit
        // change, so it always holds the last requested CPB state.
        //
        // The P-state definitions are snapshotted without touching any MSR:
        // PStateDef_perCore is maintained by dumpPstate() (work loop init and
        // the user client writePstate() path), so it already holds the current
        // table — including the user's custom frequency settings. A plain
        // memory copy keeps this path completely lock free.
        wakePstateRestorePending = false;
        wakePstateVerifyPending = false;
        stopWorkLoop();
        memcpy(sleepState.pstate, PStateDef_perCore, sizeof(sleepState.pstate));
    } else if (1 == powerStateOrdinal && sleepState.sleep) {
        // Waking up — see sleep branch above for the no-IOLog rationale.
        sleepState.sleep = false;
        wakePstateRetryLeft = 5;
        wakePstateRestorePending = true;
        wakePstateVerifyPending = false;
        wakePstateSkipInitDump = true;
        // 0.7.6 (T8 / O24): Set the "energy baseline needs rebuilding" flag.
        // After S3 the RAPL counter may restart from 0, and subtracting the
        // pre-sleep baseline after waking gives a huge delta => the first power
        // reading shows a huge spike.
        //
        // 0.7.6 (Round 4 M3): The set point is placed in the **wake** branch
        // rather than the sleep branch --
        // the work loop is still disabled at that moment, so no tick can
        // consume the flag first.
        // If it were placed in the sleep branch, the work loop thread could be
        // inside updatePackageEnergy() at that moment, and the true written by
        // the PM thread would be cleared to false by it => the flag is lost =>
        // the spike still appears
        // (window ~us / tick 50-1200 ms, probability about 1e-6 per sleep, but
        // the consequence is exactly the symptom O24 is meant to eliminate).
        pwrNeedRebaseline = true;
        resumeWorkLoop();
    }

    return kIOPMAckImplied;
}

void AMDRyzenCPUPowerManagement::fetchOEMBaseBoardInfo(){
    auto efiRT = EfiRuntimeServices::get();
    uint32_t att = 0;
    uint64_t sizee = BASEBOARD_STRING_MAX;
    uint64_t efistat;
    efistat = efiRT->getVariable(OC_OEM_VENDOR_VARIABLE_NAME, &EfiRuntimeServices::LiluVendorGuid,
                                 &att, &sizee, boardVender);
    
    sizee = BASEBOARD_STRING_MAX;
    efistat = efiRT->getVariable(OC_OEM_BOARD_VARIABLE_NAME, &EfiRuntimeServices::LiluVendorGuid,
                                 &att, &sizee, boardName);
    boardInfoValid = efistat == EFI_SUCCESS;
    IOLog("MB: %s %s\n", boardName, boardVender);
}

bool AMDRyzenCPUPowerManagement::read_msr(uint32_t addr, uint64_t *value){
    
    uint32_t lo, hi;
    //    IOLog("AMDCPUSupport lalala \n");
    int err = rdmsr_carefully(addr, &lo, &hi);
    //    IOLog("AMDCPUSupport rdmsr_carefully %d\n", err);
    
    if(!err) *value = lo | ((uint64_t)hi << 32);
    
    return err == 0;
}

bool AMDRyzenCPUPowerManagement::write_msr(uint32_t addr, uint64_t value){
    if(wrmsr_carefully){
        uint32_t lo = value & 0xffffffff;
        uint32_t hi = value >> 32;
        return (*wrmsr_carefully)(addr, lo, hi) == 0;
    }
    
    //Fall back with unsafe method
    wrmsr64(addr, value);
    
    //If failed, we've already panic and starting reboot. So just return true.
    return true;
}

// 0.7.6: Unified alert entry point.
//
// kunc_alert stays nullptr when _KUNCUserNotificationDisplayAlert fails to
// resolve.
// The old UserClient had one unconditional dereference each in hasPrivilege()
// and externalMethod() ((*(fProvider->kunc_alert))(...)) --
// combined with the kextloadAlerts++ at cpp:50 (incremented once per round
// when the symbol is missing),
// the very first call from userspace could crash the kernel.
//
// The null check is now done uniformly here:
//   - alert dialog available: show the dialog, response is valid, return true;
//   - alert dialog unavailable: degrade gracefully to IOLog, response is set to
//     0, return false.
//     "The user was not asked" must never be treated as "the user agreed" --
//     the caller must degrade gracefully on its own.
bool AMDRyzenCPUPowerManagement::presentAlert(const char *title, const char *body,
                                               const char *btn1, const char *btn2, const char *btn3,
                                               unsigned int *response){
    // 0.7.6 (Round 2 F4): The sentinel value is UINT_MAX rather than 0 -- 0 is
    // a **legitimate button index**
    // (the default button of CFUserNotification). If 0 is used to mean "the
    // user was not asked",
    // any caller that ignores the bool return value will misread "not asked" as
    // "the user pressed the default button".
    if(response) *response = UINT_MAX;
    
    if(!kunc_alert){
        IOLog("AMDCPUSupport: user alert unavailable (%s): %s\n",
              title ? title : "", body ? body : "");
        return false;
    }
    
    (*kunc_alert)(0, 0, NULL, NULL, NULL, title, body, btn1, btn2, btn3, response);
    return true;
}

void AMDRyzenCPUPowerManagement::registerRequest(){
    uint32_t now = (uint32_t)(getCurrentTimeNs() / 1000000);
    
    estimatedRequestTimeInterval = now - timeOfLastMissedRequest;
    timeOfLastMissedRequest = now;
}

// 0.7.6: updateClockSpeed() has been removed -- it had no call sites at all
// (dead code).
// effFreq_perCore is maintained by calculateEffectiveFrequency() (the
// APERF/MPERF difference),
// and is no longer derived from the P-state status registers.

void AMDRyzenCPUPowerManagement::calculateEffectiveFrequency(uint8_t physical){
    
    uint32_t APERF_lo, APERF_hi;
    uint32_t MPERF_lo, MPERF_hi;
    
    /**
     * The effective frequency interface provides +/- 50MHz accuracy if the following constraints are met:
     * • Effective frequency is read at most one time per millisecond.
     * • When reading or writing Core::X86::Msr::MPERF and Core::X86::Msr::APERF software executes only
     *  MOV instructions, and no more than 3 MOV instructions, between the two RDMSR or WRMSR
     *  instructions.
     * • Core::X86::Msr::MPERF and Core::X86::Msr::APERF are invalid if an overflow occurs.
    */
    __asm__ volatile("movl $0xe8, %%ecx;"
                     "rdmsr;"
                     "movl %%eax, %0;"
                     "movl %%edx, %1;"
                     "movl $0xe7, %%ecx;"
                     "rdmsr;"
                     : "=r"(APERF_lo), "=r"(APERF_hi), "=a"(MPERF_lo), "=d"(MPERF_hi)
                     :
                     : "%ecx"
                    );
    
    uint64_t APERF = APERF_lo | ((uint64_t)APERF_hi << 32);
    uint64_t MPERF = MPERF_lo | ((uint64_t)MPERF_hi << 32);;

    if(!freqCountersSeeded[physical]){
        // A failed boot-time seed (initWorkLoop) left the baselines at 0;
        // seed from this first successful read instead of reporting one
        // sample scaled from cumulative-since-reset counters.
        lastAPERF_perCore[physical] = APERF;
        lastMPERF_perCore[physical] = MPERF;
        freqCountersSeeded[physical] = true;
        return;
    }
        
    uint64_t lastAPERF = lastAPERF_perCore[physical];
    uint64_t lastMPERF = lastMPERF_perCore[physical];
    
    lastAPERF_perCore[physical] = APERF;
    lastMPERF_perCore[physical] = MPERF;
    //If an overflow of either the MPERF or APERF register occurs between read of last MPERF and
    //read of last APERF, the effective frequency calculated in is invalid.
    if(APERF <= lastAPERF || MPERF <= lastMPERF) {
//        IOLog("AMDCPUSupport::calculateEffectiveFrequency: frequency is invalid!!!");
        lastAPERF_perCore[physical] = APERF;
        lastMPERF_perCore[physical] = MPERF;
        return;
    }
    
    float freqP0 = PStateDefClock_perCore[0];
    
    // A P0 definition we could not read leaves the cached clock at 0. Scaling
    // by it would report a bogus frequency, so keep the last good value.
    if(freqP0 <= 0) return;
    
    uint64_t deltaAPERF = APERF - lastAPERF;
//    float effFreq = ((float)deltaAPERF / (float)(MPERF - lastMPERF)) * freqP0;
    
//    effFreq_perCore[physical] = effFreq;
    uint64_t deltaMPERF = MPERF - lastMPERF;
    if (deltaMPERF != 0) {
        float effFreq = ((float)deltaAPERF / (float)(deltaMPERF)) * freqP0;
        effFreq_perCore[physical] = effFreq;
    }
}

void AMDRyzenCPUPowerManagement::updateInstructionDelta(uint8_t cpu_num){
    uint64_t insCount;
    
    if(!read_msr(kMSR_PERF_IRPC, &insCount))
        return;
    
    
    //Skip if overflowed
    if(lastInstructionDelta_perCore[cpu_num] > insCount) return;
    
//    uint64_t delta = insCount - lastInstructionDelta_perCore[cpu_num];
    instructionDelta_perCore[cpu_num] = insCount - lastInstructionDelta_perCore[cpu_num];
    
    lastInstructionDelta_perCore[cpu_num] = insCount;
    
    //write_msr(kMSR_PERF_IRPC, 0);
    
    
    //Calculate load index
//    float estimatedInstRet = (effFreq_perCore[cpu_num] * 1000000);
//    estimatedInstRet = estimatedInstRet * (actualUpdateTimeInterval * 0.001);
//    float index = (float)delta / estimatedInstRet;
//
//    float growth = 3200;
//    loadIndex_PerCore[cpu_num] = log10f(min(index,1) * growth) / log10f(growth);
}

void AMDRyzenCPUPowerManagement::applyPowerControl(uint8_t pstate){
    struct Args {
        AMDRyzenCPUPowerManagement* provider;
        uint8_t pstate;
    };

    Args args = { this, pstate };

    mp_rendezvous(nullptr, [](void *arg) {
        auto args = static_cast<Args*>(arg);
        auto provider = args->provider;
        auto pstate = args->pstate;

        if(pstate != 255) provider->PStateCtl = pstate;
        provider->sleepState.PStateCtl = provider->PStateCtl;
        provider->write_msr(kMSR_PSTATE_CTL, (uint64_t)(provider->PStateCtl & 0x7));
    }, nullptr, &args);
}
uint8_t AMDRyzenCPUPowerManagement::getPowerControl(){
    uint64_t val;
    read_msr(kMSR_PSTATE_CTL, &val);
    return val & 0x7;
}

bool AMDRyzenCPUPowerManagement::setCPBState(bool enabled){
    if (ADDPR(debugEnabled)) IOLog("AMDCPUSupport::setCPBState enabled is %s\n", enabled?"true":"false");

    if(!cpbSupported) return false;

    uint64_t hwConfig;
    if(!read_msr(kMSR_HWCR, &hwConfig)){
        if (ADDPR(debugEnabled)) IOLog("AMDCPUSupport::setCPBState: failed to read HWCR\n");
        return false;
    }
    
    if(enabled){
        hwConfig &= ~(1 << 25);
    } else {
        hwConfig |= (1 << 25);
    }
    
    struct Args {
        AMDRyzenCPUPowerManagement* provider;
        const uint64_t* hwConfig;
        bool writeOk;
    };

    // Report back whether every CPU accepted the write: only a fully applied
    // change may update the cached state the wake path restores from.
    // (Concurrent false stores to writeOk are identical bytes, so the shared
    // flag cannot tear on x86.)
    Args args = { this, &hwConfig, true };

    mp_rendezvous(nullptr, [](void *arg) {
        auto args = static_cast<Args*>(arg);
        if(!args->provider->write_msr(kMSR_HWCR, *args->hwConfig))
            args->writeOk = false;
    }, nullptr, &args);

    if(!args.writeOk){
        if (ADDPR(debugEnabled)) IOLog("AMDCPUSupport::setCPBState: failed to write HWCR\n");
        return false;
    }

    // Keep the cached CPB state in sync with what was actually requested.
    // restoreWakeState() decides the CpbDis bit from this value, so without
    // this update the wake path would restore the boot-time default instead
    // of the last explicitly chosen state.
    sleepState.cpb = enabled;

    return true;
}

bool AMDRyzenCPUPowerManagement::getCPBState(){
    uint64_t hwConfig;
    if(!read_msr(kMSR_HWCR, &hwConfig)){
        if (ADDPR(debugEnabled)) IOLog("AMDCPUSupport::getCPBState: failed to read HWCR\n");
        // Fall back to the last state we know about. setCPBState() keeps this
        // in sync with every explicit change, so it reflects the last requested
        // state even if the hardware read fails.
        return sleepState.cpb;
    }

    return !((hwConfig >> 25) & 0x1);
}

inline float AMDRyzenCPUPowerManagement::getPackageTemp() {
    IOPCIAddressSpace space;
    space.bits = 0x00;
    
    fIOPCIDevice->configWrite32(space, (UInt8)kFAMILY_17H_PCI_CONTROL_REGISTER, (UInt32)kF17H_M01H_THM_TCON_CUR_TMP);
    uint32_t temperature = fIOPCIDevice->configRead32(space, kFAMILY_17H_PCI_CONTROL_REGISTER + 4);
    
    
    bool tempOffsetFlag = (temperature & kF17H_TEMP_OFFSET_FLAG) != 0;
    temperature = (temperature >> 21) * 125;
    
    float t = temperature * 0.001f;
    
    t -= tempOffset;
    
    if (tempOffsetFlag)
        t -= 49.0f;
    
    return t;
}

void AMDRyzenCPUPowerManagement::updatePackageTemp(){
    float sum = 0;
    for (int i = 0; i < HF_TEMP_SAMPLE_LEN; i++) sum += tempSamples[i];
    PACKAGE_TEMPERATURE_perPackage[0] = sum * HF_TEMP_SAMPLE_LENREP;
}

void AMDRyzenCPUPowerManagement::updatePackageEnergy(){
    
    // 0.7.6: When _tscFreq is missing, xnuTSCFreq is the default value (1), and
    // the resulting "seconds" is
    // garbage, so the power reading is meaningless. In that case simply do not
    // update, and keep the previous reading.
    // The same applies when the RAPL unit register cannot be read
    // (raplValid == false).
    if(!tscFreqValid || !raplValid) return;
    
    uint64_t ctsc = rdtsc64();

    uint64_t msr_value_buf = 0;
    // 0.7.6 (T8 / O12): Check the return value of read_msr().
    // Previously, on failure msr_value_buf stayed 0 => energyValue = 0 => the
    // wraparound branch was taken =>
    // delta became an astronomical number => a huge false spike appeared in the
    // power reading (and the baseline was written as 0,
    // so reading again gives another spike).
    // On failure skip this sample: keep the previous uniPackageEnergy and leave
    // the baseline untouched.
    if(!read_msr(kMSR_PKG_ENERGY_STAT, &msr_value_buf)){
        if(ADDPR(debugEnabled))
            IOLog("AMDCPUSupport::updatePackageEnergy: failed to read RAPL energy, sample skipped\n");
        return;
    }

    uint32_t energyValue = (uint32_t)(msr_value_buf & 0xffffffff);

    // 0.7.6 (T8 / O24): Rebuild the baseline after sleep/wake.
    // After S3 the RAPL counter may restart from 0, and subtracting the
    // pre-sleep baseline at that point gives
    // a huge delta. The sample that rebuilds the baseline produces no power
    // value (the previous reading is kept),
    // and only aligns the baseline with the current value.
    if(pwrNeedRebaseline){
        pwrNeedRebaseline = false;
        lastUpdateEnergyValue = energyValue;
        pwrLastTSC = ctsc;
        if(ADDPR(debugEnabled))
            IOLog("AMDCPUSupport::updatePackageEnergy: energy baseline re-established after sleep\n");
        return;
    }

    // 0.7.6 (T8 / O12): 32-bit counter wraparound uses unsigned natural
    // wraparound.
    // The original expression `UINT32_MAX - lastUpdateEnergyValue` dropped the
    // `1 + energyValue` segment on a real wraparound.
    uint32_t energyDelta = (uint32_t)(energyValue - lastUpdateEnergyValue);

    double seconds = (ctsc - pwrLastTSC) / (double)(xnuTSCFreq);
    // 0.7.6 (T8 / O24): Division by zero protection -- when the TSC has not
    // advanced (the interval between two samples is extremely short),
    // seconds is 0 and dividing gives +inf, which is a meaningless value to
    // the outside world.
    // The xnuTSCFreq == 0 case is blocked by tscFreqValid in start() as well
    // (a symbol existing does not mean its value is valid, see Round 4 M5).
    if(seconds <= 0.0) return;

    // 0.7.6 (T8 / O12): Corrected conversion, aligned with LHM's Amd17Cpu.cs:
    //     Power(W) = delta ESU x 2^-ESU(J) / delta seconds
    // pwrTimeUnit is not included -- TU (time granularity 2^-TU seconds) only
    // makes sense when using RAPL's own
    // timestamps; the time here comes from the TSC and has nothing to do with
    // TU.
    double eCorrected = (pwrEnergyUnit * (double)energyDelta) / seconds;

    // 0.7.6 (T8 / O12): The legacy formula additionally multiplied by
    // `pwrTimeUnit * 1000` --
    // a factor with no dimensional justification (absent from LHM's reference
    // implementation), and the reason the current power reading is
    // systematically low. Per the Q1 decision (b), **the external value stays
    // the legacy one**: the corrected value is only computed side by side here,
    // compared under -amdpdbg as dual values for one week, and switched as the
    // external value in a separate commit once confirmed correct.
    //
    // The parenthesis placement is strictly identical to the legacy code
    // (`e *= pwrTimeUnit * 1000`):
    // floating-point multiplication is not associative; the last bits of
    // (e * pwrTimeUnit) * 1000 and e * (pwrTimeUnit * 1000) can differ --
    // the external value must be bit-identical to 0.7.5 for the comparison to
    // work.
    double eLegacy = eCorrected * (pwrTimeUnit * 1000.0);

    uniPackageEnergy = eLegacy;

    // 0.7.6 (T8 / O12, Q1=b): Dual-value comparison log (-amdpdbg, once every
    // 30 s).
    if(ADDPR(debugEnabled)){
        uint64_t nowNs = getCurrentTimeNs();
        if(nowNs - lastPowerDiagNs > 30ULL * 1000000000ULL){
            lastPowerDiagNs = nowNs;
            IOLog("AMDCPUSupport::updatePackageEnergy: legacy %.3f W | corrected %.3f W "
                  "(delta %+.3f W, ratio %.4f)\n",
                  eLegacy, eCorrected, eCorrected - eLegacy,
                  eLegacy != 0.0 ? eCorrected / eLegacy : 0.0);
        }
    }

    lastUpdateEnergyValue = energyValue;
    pwrLastTSC = rdtsc64();
}


bool AMDRyzenCPUPowerManagement::dumpPstate(uint64_t buf[8], bool allowLog, bool updateCache,
                                            uint8_t *readOkOut){

    bool allOk = true;
    uint8_t readOk = 0;
    for (uint32_t i = 0; i < kMSR_PSTATE_LEN; i++) {
        uint64_t msr_value_buf = 0;
        if (!read_msr(kMSR_PSTATE_0 + i, &msr_value_buf)) {
            if (allowLog && ADDPR(debugEnabled)) IOLog("AMDCPUSupport::dumpPstate: failed to read P-state %u\n", i);
            if(buf != nullptr) buf[i] = 0;
            allOk = false;
            continue;
        }

        readOk |= (uint8_t)(1U << i);

        uint32_t curCpuDfsId = (uint32_t)((msr_value_buf >> 8) & 0x3f);
        uint32_t curCpuFid = (uint32_t)(msr_value_buf & 0xff);
        float clock = curCpuDfsId ? (float)curCpuFid / (float)curCpuDfsId * 200.0F : 0.0F;

        if(updateCache){
            PStateDef_perCore[i] = msr_value_buf;
            PStateDefClock_perCore[i] = clock;
        }
        if (allowLog && ADDPR(debugEnabled)) IOLog("AMDCPUSupport::dumpPstate: Index: %u, value: %llu\n", i, msr_value_buf);
        if(buf != nullptr) buf[i] = msr_value_buf;
    };

    if(readOkOut != nullptr) *readOkOut = readOk;
    return allOk;
}

void AMDRyzenCPUPowerManagement::updatePstateCache(const uint64_t *buf, uint8_t readOkMask){
    for(uint32_t i = 0; i < kMSR_PSTATE_LEN; i++){
        // Only commit entries the readback actually read. A failed rdmsr
        // leaves a zero in the buffer and must not wipe the cached entry.
        if((readOkMask & (uint8_t)(1U << i)) == 0) continue;
        uint32_t dfs = (uint32_t)((buf[i] >> 8) & 0x3f);
        uint32_t fid = (uint32_t)(buf[i] & 0xff);
        PStateDef_perCore[i] = buf[i];
        PStateDefClock_perCore[i] = dfs ? (float)fid / (float)dfs * 200.0F : 0.0F;
    }
}

static bool pstateDefinitionValid(uint64_t def){
    return def && ((def >> 8) & 0x3f) && (def & 0xff);
}

static bool pstateTableHasValidEntry(const uint64_t *table){
    for(uint32_t i = 0; i < 8; i++){
        if(pstateDefinitionValid(table[i])) return true;
    }
    return false;
}

static bool pstateTableMatches(const uint64_t *expected, const uint64_t *observed, uint8_t readOkMask){
    const uint64_t protectedMask = (1ULL << 63) | 0x3fffULL;
    for(uint32_t i = 0; i < 8; i++){
        // Unreadable entries cannot be verified; skip them instead of
        // reporting a mismatch against the zero placeholder.
        if((readOkMask & (uint8_t)(1U << i)) == 0) continue;
        bool expectedValid = pstateDefinitionValid(expected[i]);
        if(expectedValid != pstateDefinitionValid(observed[i])) return false;
        if(expectedValid && ((expected[i] ^ observed[i]) & protectedMask)) return false;
    }
    return true;
}

bool AMDRyzenCPUPowerManagement::verifyPstateTable(const uint64_t *expected, bool allowLog){
    uint64_t observed[8] {};
    uint8_t readOk = 0;
    dumpPstate(observed, allowLog, false, &readOk);
    // A failed rdmsr must not be mistaken for a content mismatch: compare
    // every entry the readback could read, and only report failure when
    // nothing was readable or a readable entry genuinely differs. Otherwise
    // a platform whose higher PSTATEDEF MSRs are unreadable would retry a
    // perfectly successful restore on every wake.
    if(readOk == 0) return false;
    if(!pstateTableMatches(expected, observed, readOk)) return false;
    updatePstateCache(observed, readOk);
    return true;
}

bool AMDRyzenCPUPowerManagement::verifyWakePstate(){
    return verifyPstateTable(sleepState.pstate, false);
}

bool AMDRyzenCPUPowerManagement::writePstate(const uint64_t *buf){
    struct Args {
        AMDRyzenCPUPowerManagement* provider;
        const uint64_t* buf;
        bool writeOk;
    };
    Args args = { this, buf, true };

    mp_rendezvous(nullptr, [](void *obj) {
        auto args = static_cast<Args*>(obj);
        auto provider = args->provider;

        for (uint32_t i = 0; i < kMSR_PSTATE_LEN; i++) {
            uint64_t def = args->buf[i];
            if(!pstateDefinitionValid(def)) continue;
            if(!provider->write_msr(provider->kMSR_PSTATE_0 + i, def)) args->writeOk = false;
        }
    }, nullptr, &args);

    if(!args.writeOk) return false;
    if(!verifyPstateTable(buf, true)) return false;
    // Drop the boot-dump retry state only after the new table is verified:
    // a failed user write must not cancel a pending re-dump of last-good.
    pstateDumpPending = false;
    pstateDumpRetryExhausted = false;
    wakePstateRestorePending = false;
    wakePstateVerifyPending = false;
    return true;
}

bool AMDRyzenCPUPowerManagement::restoreWakeState(){
    struct Args {
        AMDRyzenCPUPowerManagement* provider;
        const uint64_t* pstateBuf;
        uint64_t hwcr;
        uint8_t pstateCtl;
        bool updateHWCR;
        bool anyPstate;
        bool writeOk;
    };

    bool anyPstate = pstateTableHasValidEntry(sleepState.pstate);

    Args args = { this, sleepState.pstate, 0, sleepState.PStateCtl, false, anyPstate, true };

    if (cpbSupported) {
        uint64_t hwcr;
        if (read_msr(kMSR_HWCR, &hwcr)) {
            if (sleepState.cpb) {
                hwcr &= ~((uint64_t)1 << 25);
            } else {
                hwcr |= ((uint64_t)1 << 25);
            }
            args.hwcr = hwcr;
            args.updateHWCR = true;
        } else if (ADDPR(debugEnabled)) {
            IOLog("AMDCPUSupport::restoreWakeState: failed to read HWCR, skipping CPB restore\n");
        }
    }

    mp_rendezvous(nullptr, [](void *arg) {
        auto args = static_cast<Args*>(arg);
        auto provider = args->provider;

        if (args->updateHWCR && !provider->write_msr(kMSR_HWCR, args->hwcr))
            args->writeOk = false;

        for (uint32_t i = 0; i < kMSR_PSTATE_LEN; i++) {
            uint64_t def = args->pstateBuf[i];
            if(!pstateDefinitionValid(def)) continue;
            if(!provider->write_msr(provider->kMSR_PSTATE_0 + i, def)) args->writeOk = false;
        }

        if(args->anyPstate &&
           !provider->write_msr(kMSR_PSTATE_CTL, (uint64_t)(args->pstateCtl & 0x7)))
            args->writeOk = false;
    }, nullptr, &args);

    return args.anyPstate && args.writeOk;
}

bool AMDRyzenCPUPowerManagement::initSuperIO(uint16_t *chipIntel){
    
    superIO = nullptr;
    if(!superIO) superIO = ISSuperIONCT668X::getDevice(&savedSMCChipIntel);
    if(!superIO) superIO = ISSuperIONCT67XXFamily::getDevice(&savedSMCChipIntel);
    if(!superIO) superIO = ISSuperIOIT86XXEFamily::getDevice(&savedSMCChipIntel);
    
    *chipIntel = savedSMCChipIntel;
    
    return superIO != nullptr;
}

uint32_t AMDRyzenCPUPowerManagement::getPMPStateLimit(){
    return pmRyzen_pstatelimit;
}

void AMDRyzenCPUPowerManagement::setPMPStateLimit(uint32_t state){
    pmRyzen_pstatelimit = min(2, state);
    if(state > 0){
        pmRyzen_PState_reset();
    }
}

uint32_t AMDRyzenCPUPowerManagement::getHPcpus(){
    return pmRyzen_hpcpus;
}

EXPORT extern "C" kern_return_t amdryzencpupm_kern_start(kmod_info_t *, void *) {
    // Report success but actually do not start and let I/O Kit unload us.
    // This works better and increases boot speed in some cases.
    PE_parse_boot_argn("liludelay", &ADDPR(debugPrintDelay), sizeof(ADDPR(debugPrintDelay)));
    ADDPR(debugEnabled) = checkKernelArgument("-amdpdbg");
    
//    IOLog("AMDCPUSupport::enter dlinking..\n");
//
//
//    pmRyzen_symtable._wrmsr_carefully = lookup_symbol("_wrmsr_carefully");
//    pmRyzen_symtable._KUNCUserNotificationDisplayAlert = lookup_symbol("_KUNCUserNotificationDisplayAlert");
//    pmRyzen_symtable._cpu_to_processor = lookup_symbol("_cpu_to_processor");
//    pmRyzen_symtable._tscFreq = lookup_symbol("_tscFreq");
//    pmRyzen_symtable._pmDispatch = lookup_symbol("_pmDispatch");
//    pmRyzen_symtable._pmUnRegister = lookup_symbol("_pmUnRegister");
//    pmRyzen_symtable._cpu_NMI_interrupt = lookup_symbol("_cpu_NMI_interrupt");
//    pmRyzen_symtable._NMIPI_enable = lookup_symbol("_NMIPI_enable");
//    pmRyzen_symtable._i386_cpu_IPI = lookup_symbol("_i386_cpu_IPI");
//    IOLog("AMDCPUSupport::enter link finished.\n");
    
    return KERN_SUCCESS;
}

EXPORT extern "C" kern_return_t amdryzencpupm_kern_stop(kmod_info_t *, void *) {
    // It is not safe to unload VirtualSMC plugins!
    return KERN_FAILURE;
}



