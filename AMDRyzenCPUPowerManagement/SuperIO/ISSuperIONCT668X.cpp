//
//  ISSuperIONCT6683.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach on 5/17/20.
//

#include "ISSuperIONCT668X.hpp"

ISSuperIONCT668X::ISSuperIONCT668X(int psel, uint16_t addr, uint16_t chipIntel){
    lpcPortSel = psel;
    // 0.7.6 (FR-S2): EC port 1 (base + 4), not port 0.
    chipAddr = addr + NCT668X_EC_PORT_OFFSET;
    
    activeFansOnSystem = NCT668X_MAX_NUMFAN;
    for (int i = 0; i < NCT668X_MAX_NUMFAN; i++) fanControlMode[i] = 1;
}

ISSuperIONCT668X* ISSuperIONCT668X::getDevice(uint16_t *chipIntel){
    
    i386_ioport_t regport = 0;
    uint8_t deviceID=0, revision=0;
    bool found = false;
    int portSel = 0;
    IOLog("probe NCT668X\n");
    
    for (; portSel < 2; portSel++) {
        regport = ISLPCPort::kREGISTER_PORTS[portSel];
        
        //open port
        outb(regport, CHIP_SIO_OPEN);
        outb(regport, CHIP_SIO_OPEN);
        
        
        deviceID = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_ID_REG);
        revision = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_REVISION_REG);
        found = false;
        
        switch (((deviceID << 8) | revision) & 0xfff0) {
            case CHIP_NCT6681:
            case CHIP_NCT6683:
                found = true;
                IOLog("NCT668X chip identified\n");
                break;
                
            default:
                
                break;
        }
        
        
        if(found) break;
        else{
            //close port
            outb(regport, CHIP_SIO_CLOSE);
            //668X needs additional step to close port.
            outb(regport, 0x02);
            outb(regport, 0x02);
        }
    }
    *chipIntel = (deviceID << 8) | revision;
    if(!found) return nullptr;
    
    IOLog("SMC Chip id:%X revision:%X \n", deviceID, revision);
    ISLPCPort::select(portSel, CHIP_HWM_LDN);
    
    uint16_t devAddr = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER) & (~7);
    
    IOLog("Chip address: 0x%X\n", devAddr);
    // 0.7.6 (FR-S2): Linux nct6683_find() fails when the EC base port is unconfigured.
    if(devAddr == 0){
        IOLog("NCT668X EC base I/O port unconfigured\n");
        outb(regport, CHIP_SIO_CLOSE);
        outb(regport, 0x02);
        outb(regport, 0x02);
        return nullptr;
    }
    
    //Now that the present of chip is confirmed, disable IO address space lock.
    uint8_t conf = 0;
    switch (*chipIntel) {
        //in short these is all of what we currentlt supports.
        case CHIP_NCT6681:
        case CHIP_NCT6683:
            // 0.7.6 (FR-S2): Set the logical-device enable bit only when it is clear, and keep
            // the other bits (Linux nct6683.c: superio_outb(SIO_REG_ENABLE, val | 0x01)). The
            // old code wrote 'conf & 0x01' when the bit was already set, clearing the rest.
            conf = ISLPCPort::readByte(portSel, 0x30);
            if(!(conf & 0x01)){
                ISLPCPort::writeByte(portSel, 0x30, conf | 0x01);
            }
            break;
            
        default:
            break;
    }
    
    //close port
    outb(regport, CHIP_SIO_CLOSE);
    outb(regport, 0x02);
    outb(regport, 0x02);
    
    return new ISSuperIONCT668X(portSel, devAddr, *chipIntel);
}

uint8_t ISSuperIONCT668X::readByte(uint16_t addr){
    outb(chipAddr + EC_BANK_REG_OFFSET, 0xff);
    outb(chipAddr + EC_BANK_REG_OFFSET, addr >> 8);
    outb(chipAddr + EC_INDEX_REG_OFFSET, addr & 0xff);
    return inb(chipAddr + EC_DAT_REG_OFFSET);
}

uint16_t ISSuperIONCT668X::readWord(uint16_t addr){
    return (readByte(addr) << 8) | readByte(addr + 1);
}

void ISSuperIONCT668X::writeByte(uint16_t addr, uint8_t val){
    outb(chipAddr + EC_BANK_REG_OFFSET, 0xff);
    outb(chipAddr + EC_BANK_REG_OFFSET, addr >> 8);
    outb(chipAddr + EC_INDEX_REG_OFFSET, addr & 0xff);
    outb(chipAddr + EC_DAT_REG_OFFSET, val);
}

int ISSuperIONCT668X::getNumberOfFans(){
    return activeFansOnSystem;
}

const char *ISSuperIONCT668X::getReadableStringForFan(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return nullptr;
    //TODO: label fans
    return kFAN_READABLE_STRS[0];
}

uint32_t ISSuperIONCT668X::getRPMForFan(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanRPMs[fan];
}

bool ISSuperIONCT668X::getFanAutoControlMode(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanControlMode[fan] != 0;
}

uint8_t ISSuperIONCT668X::getFanThrottle(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanThrottles[fan];
}

void ISSuperIONCT668X::updateFanRPMS(){
   
    for (int i = 0; i < activeFansOnSystem; i++) {
        int v = (int)readWord(FAN_RPM_REGS(i));
        fanRPMs[i] = v;
//        IOLog("fan %d: %d\n", i, (int)v);
    }
}

void ISSuperIONCT668X::updateFanControl(){
    // 0.7.6 (FR-S2): Report the real control mode from the manual-mode bitmask.
    uint8_t manualMask = readByte(FAN_CTRL_MODE_REG);
    for (int i = 0; i < NCT668X_MAX_NUMPWM; i++) {
        fanControlMode[i] = (manualMask & (1u << i)) ? 0 : 1;
        fanThrottles[i] = readByte(FAN_PWM_REGS(i));
    }
}

// 0.7.6 (FR-S2): Sequence from LibreHardwareMonitor Nct677X.cs (NCT6683D/6686D/6687D):
// request, set the manual bit, write the command, done. Linux nct6683.c uses the same
// request/command/done registers. Only the 8 PWM outputs are controllable.
void ISSuperIONCT668X::overrideFanControl(int fan, uint8_t thr){
    if(fan < 0 || fan >= NCT668X_MAX_NUMPWM) return;
    uint8_t bit = (uint8_t)(1u << fan);
    if(!fanRestoreRequired[fan]){
        fanDefaultControlMode[fan] = readByte(FAN_CTRL_MODE_REG) & bit;
        fanDefaultPwmCommand[fan] = readByte(FAN_PWMCMD_REGS(fan));
        fanRestoreRequired[fan] = true;
    }
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_REQ);
    IOSleep(50);
    writeByte(FAN_CTRL_MODE_REG, readByte(FAN_CTRL_MODE_REG) | bit);
    writeByte(FAN_PWMCMD_REGS(fan), thr);
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_DONE);
    IOSleep(50);
}

void ISSuperIONCT668X::setDefaultFanControl(int fan){
    if(fan < 0 || fan >= NCT668X_MAX_NUMPWM) return;
    if(!fanRestoreRequired[fan]) return;
    uint8_t bit = (uint8_t)(1u << fan);
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_REQ);
    IOSleep(50);
    uint8_t mode = readByte(FAN_CTRL_MODE_REG);
    writeByte(FAN_CTRL_MODE_REG, (uint8_t)((mode & ~bit) | fanDefaultControlMode[fan]));
    writeByte(FAN_PWMCMD_REGS(fan), fanDefaultPwmCommand[fan]);
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_DONE);
    IOSleep(50);
    fanRestoreRequired[fan] = false;
}
