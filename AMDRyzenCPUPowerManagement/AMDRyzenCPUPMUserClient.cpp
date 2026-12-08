//
//  AMDRyzenCPUPowerManagementUserClient.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach on 2/4/20.
//

#include "AMDRyzenCPUPMUserClient.hpp"



OSDefineMetaClassAndStructors(AMDRyzenCPUPMUserClient, IOUserClient);

// 0.7.6 (O31): Output buffer length validation.
//
// IOExternalMethodArguments::structureOutputSize on entry to externalMethod() is
// the **buffer size in bytes provided by userspace** (the MIG external method
// convention), and on return it must be changed to the number of bytes actually
// produced. The original code took "how much I want to write" directly as "how
// big the buffer is", so userspace only had to supply a smaller buffer to make
// the kernel write past the end of the heap -- a userspace-controlled kernel heap
// overflow.
//
// Validate uniformly here: if the buffer is too small, return kIOReturnBadArgument
// without writing a single byte.
// (The IOExternalMethodDispatch in the SDK is an older structure without the
//  kernel's checkStructureOutputSize helper, so the same check is implemented here.)
static inline bool checkOutputSize(IOExternalMethodArguments *arguments, uint32_t requiredBytes){
    if(arguments == NULL || arguments->structureOutput == NULL) return false;
    if(arguments->structureOutputSize < requiredBytes) return false;
    arguments->structureOutputSize = requiredBytes;
    return true;
}

// 0.7.6 (O31 kind): Scalar output must be validated as well.
// scalarOutputCount on entry is the number of scalars provided by userspace (in
// UInt64 units), and scalarOutput is the buffer pointer given by userspace. When
// the pointer is NULL, writing through it is a kernel NULL pointer write --
// likewise a kernel panic triggerable from userspace.
static inline bool checkScalarOutput(IOExternalMethodArguments *arguments, uint32_t count){
    if(arguments == NULL) return false;
    if(count == 0) return true;
    if(arguments->scalarOutput == NULL) return false;
    if(arguments->scalarOutputCount < count) return false;
    arguments->scalarOutputCount = count;
    return true;
}



bool AMDRyzenCPUPMUserClient::initWithTask(task_t owningTask,
                                             void *securityToken,
                                             UInt32 type,
                                             OSDictionary *properties){
    
    if(!IOUserClient::initWithTask(owningTask, securityToken, type, properties)){
        return false;
    }
    
    token = securityToken;
    
    proc_t proc = (proc_t)get_bsdtask_info(owningTask);
    proc_name(proc_pid(proc), taskProcessBinaryName, 32);
    clientAuthorizedByUser = false;
    

    
    return true;

}

bool AMDRyzenCPUPMUserClient::start(IOService *provider){
    
    IOLog("AMDCPUSupportUserClient::start\n");
    
    bool success = IOService::start(provider);
    
    if(success){
        fProvider = OSDynamicCast(AMDRyzenCPUPowerManagement, provider);
    }
    
    return success;
}

void AMDRyzenCPUPMUserClient::stop(IOService *provider){
    IOLog("AMDCPUSupportUserClient::stop\n");
    
    fProvider = nullptr;
    IOService::stop(provider);
}

// 0.7.6 (FR-U8): The unused multiply_two_numbers() joke helper was removed.

bool AMDRyzenCPUPMUserClient::hasPrivilege(){
    // 0.7.6 (FR-U1): The provider can already be gone (stop() clears it).
    if(fProvider == nullptr) return false;
    if(fProvider->disablePrivilegeCheck) return true;
    if(clientHasPrivilege(token, kIOClientPrivilegeAdministrator) == kIOReturnSuccess) return true;
    if(clientAuthorizedByUser) return true;
    
    char buf[128];
    snprintf(buf, 128,
             "A process is trying to make changes to your system.\nAffected process name: %s\n\nAuthorize?",
             taskProcessBinaryName);
    
    unsigned int rf = 0;
    // 0.7.6: When the alert channel is unavailable (kunc_alert == nullptr) the
    // user cannot be asked => deny.
    // This used to dereference a NULL pointer unconditionally; a single call
    // from userspace could crash the kernel.
    if(!fProvider->presentAlert("AMDRyzenCPUPowerManagement", buf,
                                "Deny", "Until Process Terminate", "Once", &rf)){
        return false;
    }
    
    
    if(rf == 1){
        clientAuthorizedByUser = true;
        return true;
    }
    
    if(rf == 2){
        return true;
    }
    
    return false;
}

IOReturn AMDRyzenCPUPMUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *arguments,
                                                 IOExternalMethodDispatch *dispatch,
                                                   OSObject *target, void *reference){

    // 0.7.6 (FR-U1): stop() clears fProvider; a client that is still mid-call
    // (or calls after the provider stopped) must not dereference NULL.
    if(fProvider == nullptr || arguments == nullptr)
        return kIOReturnNotAttached;

    if (fProvider->kextloadAlerts) {
        unsigned int rf = 0;

        char buf[128];
        snprintf(buf, 128,
                 "Kext alert detected: %d",
                 fProvider->kextloadAlerts);

        // 0.7.6 (FR-U2): Show the alert once and clear it whatever the user
        // clicks. Before, only "Ok and Clear Alert" cleared the counter, so
        // pressing "Ok" (the default button) re-opened the same blocking
        // dialog on the very next call -- the app calls several times a second.
        // When the alert dialog is unavailable presentAlert() already logged it.
        fProvider->presentAlert("AMDRyzenCPUPowerManagement", buf,
                                "Ok", "Ok and Clear Alert", "WTF?", &rf);
        fProvider->kextloadAlerts = 0;
    }

    // 0.7.6 (FR-U3): Every selector that changes hardware state requires the
    // same privilege as the P-state editor (root, -amdpnopchk, or explicit user
    // approval via the kernel alert). Before, only selectors 15 and 95-97 were
    // checked: any local process could change P-state (10), CPB (12), the PM
    // P-state limit (14, 19) or trigger raw LPC port probing (90).
    // The check runs before any lock is taken: hasPrivilege() can block on a
    // user dialog.
    switch (selector) {
        case 10: case 12: case 14: case 15: case 19:
        case 95: case 96: case 97:
            if(!hasPrivilege())
                return kIOReturnNotPrivileged;
            break;
        case 90:
            // Only probing (superIO not created yet) touches LPC ports; the
            // cached answer afterwards is harmless and needs no prompt.
            if(fProvider->superIO == nullptr && !fProvider->superIOProbed && !hasPrivilege())
                return kIOReturnNotPrivileged;
            break;
        default:
            break;
    }

    fProvider->registerRequest();

    // 0.7.6 (FR-U7): The Super I/O drivers talk to index/data port pairs; two
    // concurrent calls (several app windows, or two clients) would interleave
    // the index and data accesses. Serialize every Super I/O selector, and
    // stop() takes the same lock before deleting the driver.
    bool superIOSelector = (selector >= 90 && selector <= 97);
    if(superIOSelector){
        if(fProvider->superIOLock == nullptr) return kIOReturnNoResources;
        IOLockLock(fProvider->superIOLock);
    }
    IOReturn result = dispatchSelector(selector, arguments);
    if(superIOSelector) IOLockUnlock(fProvider->superIOLock);
    return result;
}

IOReturn AMDRyzenCPUPMUserClient::dispatchSelector(uint32_t selector, IOExternalMethodArguments *arguments){

    switch (selector) {
            
        //Get PStateDef raw values for core 0
        case 0: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, (fProvider->kMSR_PSTATE_LEN) * sizeof(uint64_t))) return kIOReturnBadArgument;

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            for(uint32_t i = 0; i < fProvider->kMSR_PSTATE_LEN; i++){
                dataOut[i] = fProvider->PStateDef_perCore[i];
            }
            
            break;
        }
            
            
        //Get PStateDef floating point clock values for core 0
        case 1: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, (fProvider->kMSR_PSTATE_LEN) * sizeof(float))) return kIOReturnBadArgument;

            float *dataOut = (float*) arguments->structureOutput;
            
            for(uint32_t i = 0; i < fProvider->kMSR_PSTATE_LEN; i++){
                dataOut[i] = fProvider->PStateDefClock_perCore[i];
            }
            
            break;
        }
            
        case 2: {
            
            uint32_t numPhyCores = fProvider->totalNumberOfPhysicalCores;

            if(!checkScalarOutput(arguments, 1)) return kIOReturnBadArgument;
            arguments->scalarOutput[0] = numPhyCores;
            
            if(!checkOutputSize(arguments, numPhyCores * sizeof(float))) return kIOReturnBadArgument;

            float *dataOut = (float*) arguments->structureOutput;

            for(uint32_t i = 0; i < numPhyCores; i++){
                dataOut[i] = fProvider->effFreq_perCore[i];
            }
            
            break;
        }
        
        case 3: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, 1 * sizeof(float))) return kIOReturnBadArgument;
            
            float *dataOut = (float*) arguments->structureOutput;
            dataOut[0] = fProvider->PACKAGE_TEMPERATURE_perPackage[0];
            break;
        }
        
        //Get all data like this: [power, temp, pstateCur, clock_core_1, 2, 3 .....]
        //Yes, i am too lazy to write a struct
        case 4: {
            uint32_t numPhyCores = fProvider->totalNumberOfPhysicalCores;
            if(!checkScalarOutput(arguments, 1)) return kIOReturnBadArgument;
            arguments->scalarOutput[0] = numPhyCores;
            
            if(!checkOutputSize(arguments, (numPhyCores + 3) * sizeof(float))) return kIOReturnBadArgument;

            float *dataOut = (float*) arguments->structureOutput;
            
            dataOut[0] = (float)fProvider->uniPackageEnergy;
            dataOut[1] = fProvider->PACKAGE_TEMPERATURE_perPackage[0];
            dataOut[2] = fProvider->getPowerControl();
            
            for(uint32_t i = 0; i < numPhyCores; i++){
                dataOut[i + 3] = fProvider->effFreq_perCore[i];
            }
            
            break;
        }
            
        //Get per core raw load index
        case 5: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            dataOut[0] = 0;
            
            for(uint32_t i = 0; i < fProvider->totalNumberOfLogicalCores; i++){
                dataOut[0] += fProvider->instructionDelta_perCore[i];
            }
            
            break;
        }
            
        //Get per core load index
        case 6: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, (fProvider->totalNumberOfPhysicalCores) * sizeof(float))) return kIOReturnBadArgument;

            float *dataOut = (float*) arguments->structureOutput;
            
            // 0.7.6: Division by zero protection. When the physical core count
            // is 0, the integer division would raise #DE and crash the kernel
            // directly (a single call from userspace is enough to trigger it).
            if(fProvider->totalNumberOfPhysicalCores == 0){
                arguments->scalarOutputCount = 0;
                arguments->structureOutputSize = 0;
                break;
            }
            
            int lcpu_percore = fProvider->totalNumberOfLogicalCores / fProvider->totalNumberOfPhysicalCores;
            
            for(uint32_t i = 0; i < fProvider->totalNumberOfPhysicalCores; i++){
                float l = pmRyzen_avgload_pcpu(i * lcpu_percore);
//                dataOut[i] = fProvider->loadIndex_PerCore[i];
                dataOut[i] = l;
            }
            
            break;
        }
            
        //Get basic CPUID
        //[Family, Model, Physical, Logical, L1_perCore, L2_perCore, L3]
        case 7: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, (8) * sizeof(uint64_t))) return kIOReturnBadArgument;

            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            dataOut[0] = (uint64_t)fProvider->cpuFamily;
            dataOut[1] = (uint64_t)fProvider->cpuModel;
            dataOut[2] = (uint64_t)fProvider->totalNumberOfPhysicalCores;
            dataOut[3] = (uint64_t)fProvider->totalNumberOfLogicalCores;
            dataOut[4] = (uint64_t)fProvider->cpuCacheL1_perCore;
            dataOut[5] = (uint64_t)fProvider->cpuCacheL2_perCore;
            dataOut[6] = (uint64_t)fProvider->cpuCacheL3;
            dataOut[7] = (uint64_t)fProvider->cpuSupportedByCurrentVersion;
            
            break;
        }
        
        //Get AMDRyzenCPUPowerManagement Version String
        case 8: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, sizeof(xStringify(MODULE_VERSION)))) return kIOReturnBadArgument;
            char *dataOut = (char*) arguments->structureOutput;
            
            for(uint32_t i = 0; i < arguments->structureOutputSize; i++){
                dataOut[i] = xStringify(MODULE_VERSION)[i];
            }
            
            break;
        }
        
        //Get PState
        case 9: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;
            
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            dataOut[0] = fProvider->PStateCtl;
            
            break;
        }
        
        //Set PState
        case 10: {
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
            
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
            
            // 0.7.6 (FR-U4): PStateCtl selects one of the 8 P-states. A larger
            // value used to be truncated to uint8_t and silently masked with
            // 0x7 when written, so the cached PStateCtl (read back by selector
            // 9 and restored on wake) disagreed with what the hardware got.
            if(arguments->scalarInput[0] >= fProvider->kMSR_PSTATE_LEN)
                return kIOReturnBadArgument;
            
            fProvider->PStateCtl = (uint8_t)arguments->scalarInput[0];
            fProvider->applyPowerControl(255);
            break;
        }
            
        //Get CPB
        case 11: {
            arguments->scalarOutputCount = 0;
            
            if(!checkOutputSize(arguments, 2 * sizeof(uint64_t))) return kIOReturnBadArgument;
            
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            dataOut[0] = (uint64_t)fProvider->cpbSupported;
            dataOut[1] = (uint64_t)fProvider->getCPBState();
            break;
        }
        
        //Set CPB
        case 12: {
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
            
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
            
            if(!fProvider->cpbSupported)
                return kIOReturnNoDevice;
            
            // Report the failure back to the client instead of silently
            // pretending the change went through.
            if(!fProvider->setCPBState(arguments->scalarInput[0]==1?true:false))
                return kIOReturnError;
            
            break;
        }
            
        //Get PPM
        case 13: {
            arguments->scalarOutputCount = 0;
                
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;
                
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            dataOut[0] = (uint64_t)(fProvider->getPMPStateLimit() == 0 ? 0 : 1);
            break;
        }
            
        //Set PPM
        case 14: {
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
                
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
                
            boolean_t enabled = arguments->scalarInput[0]==1?true:false;
            
            fProvider->setPMPStateLimit(enabled ? 1 : 0);
            
            break;
        }
            
        //Set PStateDef
        case 15: {
            // Privilege is checked in externalMethod() (FR-U3).
            if(arguments->scalarInputCount != 8)
                return kIOReturnBadArgument;
            
            
            // 0.7.6 (FR-K11): writePstate() now reports why it failed:
            //   kIOReturnBadArgument -- rejected before writing (invalid DfsId,
            //                           reserved bits, VID outside the firmware's
            //                           own voltage envelope);
            //   kIOReturnIOError     -- written but readback verification failed.
            // Neither is a privilege failure; the app tells them apart.
            IOReturn wr = fProvider->writePstate(arguments->scalarInput);
            if(wr != kIOReturnSuccess)
                return wr;
            
            break;
        }
            
        //get board info
        case 16: {
            //Let's give that one more try :)
            // 0.7.6 (FR-U5): ...but only a few times. Every attempt is an EFI
            // runtime service call, and this selector is reachable by any
            // process; on a board without the OpenCore oem-* variables it used
            // to call into EFI on every single request.
            if(!fProvider->boardInfoValid && fProvider->boardInfoFetchAttempts < 3)
                fProvider->fetchOEMBaseBoardInfo();
            
            if(!checkScalarOutput(arguments, 1)) return kIOReturnBadArgument;
            arguments->scalarOutput[0] = fProvider->boardInfoValid ? 1 : 0;
            
            if(!checkOutputSize(arguments, 128)) return kIOReturnBadArgument;

            char *dataOut = (char*) arguments->structureOutput;
            
            for(uint32_t i = 0; i < 64; i++){
                dataOut[i] = fProvider->boardVender[i];
            }
            
            for(uint32_t i = 0; i < 64; i++){
                dataOut[i+64] = fProvider->boardName[i];
            }
            
            break;
        }
            
        case 17: {
            arguments->scalarOutputCount = 0;
                
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;
                
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            dataOut[0] = (uint64_t)(fProvider->getHPcpus());
            break;
        }
        
        //Get LPM
        case 18: {
            arguments->scalarOutputCount = 0;
                
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;
                
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;

            dataOut[0] = (uint64_t)(fProvider->getPMPStateLimit() == 2 ? 1 : 0);
            break;
        }
            
        //Set LPM
        case 19: {
            arguments->scalarOutputCount = 0;
            arguments->structureOutputSize = 0;
                
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
                
            boolean_t enabled = arguments->scalarInput[0]==1?true:false;
            
            fProvider->setPMPStateLimit(enabled ? 2 : 1);
            
            break;
        }
        
        //Try load SMC driver
        case 90: {
            
            arguments->scalarOutputCount = 0;
            if(!checkOutputSize(arguments, 2 * sizeof(uint64_t))) return kIOReturnBadArgument;
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            if(fProvider->superIO != nullptr){
                dataOut[0] = (uint64_t)(1);
                dataOut[1] = (uint64_t)(fProvider->savedSMCChipIntel);
                break;
            }
            
            uint16_t ci = 0;
            bool found = fProvider->initSuperIO(&ci);
            
            dataOut[0] = (uint64_t)(found ? 1 : 0);
            dataOut[1] = (uint64_t)(ci);
            break;
        }
        
        //SMC load number of fans
        case 91: {
            
            if(!fProvider->superIO)
                return kIOReturnNoDevice;

            
            arguments->scalarOutputCount = 0;
            if(!checkOutputSize(arguments, 1 * sizeof(uint64_t))) return kIOReturnBadArgument;
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            dataOut[0] = (uint64_t)(fProvider->superIO->getNumberOfFans());
            break;
        }
        
        //SMC load readable desc for fan
        case 92: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;

            arguments->scalarOutputCount = 0;
                
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
                
            // 0.7.6 (Round 3 leftover, O31 kind): The fan index comes from userspace
            // and must be range-checked before being used as an index. The
            // original implementation passed it straight to
            // getReadableStringForFan(), whose bounds check is
            // `fan > activeFansOnSystem` (off-by-one), so:
            //   - index == fan count => kFAN_READABLE_STRS[fan] reads out of
            //     bounds => reads a wild pointer from adjacent memory =>
            //     strlen(wild pointer) => kernel panic;
            //   - index > fan count  => returns nullptr => strlen(nullptr) =>
            //     kernel panic;
            //   - negative index (scalarInput is uint64 and may be negative when
            //     converted to int) => out of bounds read.
            // All three are kernel panics triggerable from userspace.
            // 0.7.6 (FR-U9): Compare in 64 bits before narrowing -- a value such
            // as 0x100000000 used to truncate to (int)0 and pass the check.
            if(arguments->scalarInput[0] >= (uint64_t)fProvider->superIO->getNumberOfFans())
                return kIOReturnBadArgument;
            int fanIndex = (int)arguments->scalarInput[0];
            
            const char *str = fProvider->superIO->getReadableStringForFan(fanIndex);
            // getReadableStringForFan() returns nullptr for an unknown index,
            // and strlen(nullptr) would panic, so one more guard is needed here.
            if(str == NULL)
                return kIOReturnBadArgument;
            
            // 0.7.6 (O31): Write the NUL terminator as well. The original strcpy
            // only copied strlen bytes without the NUL, so a caller reading it as
            // a C string would read past the end of the buffer.
            // The required capacity is therefore strlen+1.
            uint32_t strLen = (uint32_t)strlen(str);
            if(!checkOutputSize(arguments, strLen + 1)) return kIOReturnBadArgument;
            
            char *dataOut = (char*) arguments->structureOutput;
            strcpy(dataOut, str, strLen + 1);
            
            
            break;
        }
            
        //SMC fan rpms
        case 93: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;
            
            arguments->scalarOutputCount = 0;
            if(!checkOutputSize(arguments, fProvider->superIO->getNumberOfFans() * sizeof(uint64_t))) return kIOReturnBadArgument;
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            fProvider->superIO->updateFanRPMS();
            for (int i = 0; i < fProvider->superIO->getNumberOfFans(); i++) {
                dataOut[i] = fProvider->superIO->getRPMForFan(i);
            }
            
            break;
        }
            
        //SMC fan throttles and control mode
        case 94: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;
            
            arguments->scalarOutputCount = 0;
            if(!checkOutputSize(arguments, fProvider->superIO->getNumberOfFans() * sizeof(uint64_t))) return kIOReturnBadArgument;
            uint64_t *dataOut = (uint64_t*) arguments->structureOutput;
            
            fProvider->superIO->updateFanControl();
            for (int i = 0; i < fProvider->superIO->getNumberOfFans(); i++) {
                dataOut[i] = fProvider->superIO->getFanThrottle(i) << 8 | (fProvider->superIO->getFanAutoControlMode(i) ? 1 : 0);
            }
            
            break;
        }
        
        //SMC fan overrride control
        case 95: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;
            
            if(arguments->scalarInputCount != 2)
                return kIOReturnBadArgument;
            
            // 0.7.6 (FR-U9): Validate at the user-client boundary like selector
            // 92 does, instead of relying on every driver's own bounds check;
            // a PWM value above 255 is rejected rather than truncated.
            if(arguments->scalarInput[0] >= (uint64_t)fProvider->superIO->getNumberOfFans()
               || arguments->scalarInput[1] > 0xff)
                return kIOReturnBadArgument;
            
            int fanSel = (int)arguments->scalarInput[0];
            uint8_t pwm = (uint8_t)arguments->scalarInput[1];
            
            fProvider->superIO->overrideFanControl(fanSel, pwm);
            
            break;
        }
        
        //SMC fan default control
        case 96: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;
            
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
            
            // 0.7.6 (FR-U9): Same boundary validation as selector 95.
            if(arguments->scalarInput[0] >= (uint64_t)fProvider->superIO->getNumberOfFans())
                return kIOReturnBadArgument;
            
            int fanSel = (int)arguments->scalarInput[0];
            
            fProvider->superIO->setDefaultFanControl(fanSel);
            
            break;
        }
        
        //SMC Secret Undocumented feature (⁎⁍̴̛ᴗ⁍̴̛⁎)
        case 97: {
            if(!fProvider->superIO)
                return kIOReturnNoDevice;
            
            if(arguments->scalarInputCount != 1)
                return kIOReturnBadArgument;
            
            int numFan = fProvider->superIO->getNumberOfFans();
            for (int i = 0; i < numFan; i++) {
                if(arguments->scalarInput[0])
                    fProvider->superIO->overrideFanControl(i, 0xff);
                else
                    fProvider->superIO->setDefaultFanControl(i);
            }
            
            break;
        }
        
        // 0.7.6 (FR-U6): An unknown selector is an error. The default case used
        // to sit in the middle of the switch and fall out to kIOReturnSuccess,
        // so a client could not tell "unsupported" from "done".
        default: {
            IOLog("AMDCPUSupportUserClient::externalMethod: invalid method %u.\n", selector);
            return kIOReturnUnsupported;
        }
    }
    
    return kIOReturnSuccess;
}
