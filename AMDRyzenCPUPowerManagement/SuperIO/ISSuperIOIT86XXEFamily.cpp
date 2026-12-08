//
//  ISSuperIOIT86XXEFamily.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by Maurice on 25.05.20.
//

#include "ISSuperIOIT86XXEFamily.hpp"

ISSuperIOIT86XXEFamily::ISSuperIOIT86XXEFamily(int psel, uint16_t addr, uint16_t chipIntel)
{
    lpcPortSel = psel;
    chipAddr = addr;

    switch (chipIntel)
    {
        case CHIP_IT8665E:
            pwmCtrlRegs = kFAN_PWM_CTRL_REGS_8665;
            activeFansOnSystem = 5;
            break;
        case CHIP_IT8688E:
        case CHIP_IT8686E:
        default:
            activeFansOnSystem = 5;
            break;
    }
    for (int i = 0; i < IT86XXE_MAX_NUMFAN; i++)
        fanControlMode[i] = 1;
}

// 0.7.6 (FR-S4): Leave configuration mode the way LibreHardwareMonitor IT87Exit() does:
// write 0x02 to configuration-control register 0x02 (not for the secondary port 0x4E).
// The old code only selected register 0x02 and never wrote it, leaving the chip in
// configuration mode.
static void it87Exit(int portSel)
{
    if (ISLPCPort::kREGISTER_PORTS[portSel] != 0x4E)
        ISLPCPort::writeByte(portSel, 0x02, 0x02);
}

static bool it87AddressValid(uint16_t address, uint16_t verify)
{
    return address == verify && address >= 0x100 && (address & 0xF007) == 0;
}

ISSuperIOIT86XXEFamily* ISSuperIOIT86XXEFamily::getDevice(uint16_t* chipIntel)
{

    i386_ioport_t regport = 0;
    uint8_t deviceID = 0, revision = 0;
    bool found = false;
    int portSel = 0;
    IOLog("probe IT86XXE\n");

    for (; portSel < 2; portSel++)
    {
        regport = ISLPCPort::kREGISTER_PORTS[portSel];

        if (regport != 0x2E && regport != 0x4E)
        {
            break;
        }

        // open port
        outb(regport, 0x87);
        outb(regport, 0x01);
        outb(regport, 0x55);

        if (regport == 0x4E)
        {
            outb(regport, 0xAA);
        }
        else
        {
            outb(regport, 0x55);
        }

        deviceID = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_ID_REG);
        revision = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_REVISION_REG);

        switch ((deviceID << 8) | revision)
        {
            case CHIP_IT8688E:
            case CHIP_IT8686E:
            case CHIP_IT8665E:
                found = true;
                IOLog("IT%X%XE chip identified\n", deviceID, revision);
                break;
            default:
                break;
        }

        if (found)
        {
            break;
        }
        else
        {
            // close port
            it87Exit(portSel);
        }
    }

    *chipIntel = (deviceID << 8) | revision;
    if (!found)
        return nullptr;

    IOLog("SMC Chip id:%X revision:%X \n", deviceID, revision);
    ISLPCPort::select(portSel, CHIP_ENVIRONMENT_CONTROLLER_LDN);

    uint16_t devAddr = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER);

    // verify addr
    IOSleep(100);
    uint16_t devAddrVerify = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER);

    ISLPCPort::select(portSel, CHIP_GPIO_LDN);
    uint16_t gpioAddress = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER + 2);

    // verify gpio addr
    IOSleep(100);
    uint16_t gpioAddressVerify = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER + 2);

    // close port
    it87Exit(portSel);

    // 0.7.6 (FR-S4): Abort on a failed verification or an implausible base address, as
    // LibreHardwareMonitor LpcIO does, instead of logging and doing port I/O there anyway.
    if (!it87AddressValid(devAddr, devAddrVerify))
    {
        IOLog("IT%X%XE address verify failed (0x%X)\n", deviceID, revision, devAddr);
        return nullptr;
    }
    if (!it87AddressValid(gpioAddress, gpioAddressVerify))
    {
        IOLog("IT%X%XE gpio address verify failed (0x%X)\n", deviceID, revision, gpioAddress);
        return nullptr;
    }

    return new ISSuperIOIT86XXEFamily(portSel, devAddr, *chipIntel);  //TODO: Add GPIO Addr
}

uint8_t ISSuperIOIT86XXEFamily::readByte(uint16_t addr)
{
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, addr & 0xFF);
    return inb(chipAddr + CHIP_DAT_REG_OFFSET);
}

uint16_t ISSuperIOIT86XXEFamily::readWord(uint16_t addr)
{
    return (readByte(addr) << 8) | readByte(addr + 1);
}

void ISSuperIOIT86XXEFamily::writeByte(uint16_t addr, uint8_t val)
{
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, addr & 0xFF);
    outb(chipAddr + CHIP_DAT_REG_OFFSET, val);
}

int ISSuperIOIT86XXEFamily::getNumberOfFans()
{
    return activeFansOnSystem;
}

const char* ISSuperIOIT86XXEFamily::getReadableStringForFan(int fan)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return nullptr;
    return kFAN_READABLE_STRS[fan];
}

uint32_t ISSuperIOIT86XXEFamily::getRPMForFan(int fan)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return 0;
    return fanRPMs[fan];
}

bool ISSuperIOIT86XXEFamily::getFanAutoControlMode(int fan)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return true;
    return fanControlMode[fan] != 0;
}

uint8_t ISSuperIOIT86XXEFamily::getFanThrottle(int fan)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return 0;
    return fanThrottles[fan];
}

void ISSuperIOIT86XXEFamily::updateFanRPMS()
{
    for (int i = 0; i < activeFansOnSystem; i++)
    {
        int value = readByte(kFAN_RPM_REGS[i]);
        value |= readByte(kFAN_RPM_EXT_REGS[i]) << 8;

        if (value > 0x3f)
        {
            fanRPMs[i] = (value < 0xffff) ? 1.35e6f / (value * 2) : 0;
        }
        else
        {
            fanRPMs[i] = 0;
        }
    }
}

void ISSuperIOIT86XXEFamily::updateFanControl()
{
    for (int i = 0; i < activeFansOnSystem; i++)
    {
        fanControlMode[i] = (readByte(pwmCtrlRegs[i]) & 0x80) ? 1 : 0;
        fanThrottles[i] = readByte(kFAN_PWM_CTRL_EXT_REGS[i]);
    }
}

// 0.7.6 (FR-S4): Sequence from LibreHardwareMonitor IT87XX.SetControl(): save the defaults
// once, set the FAN_MAIN_CTRL enable bit only for outputs 0-2 (bits 3+ of 0x13 are not fan
// enables), clear the automatic bit of PWM_CTRL, write the duty to the EXT register.
void ISSuperIOIT86XXEFamily::overrideFanControl(int fan, uint8_t thr)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return;
    if (!fanRestoreRequired[fan])
    {
        fanDefaultControlMode[fan] = readByte(pwmCtrlRegs[fan]);
        fanDefaultExtControlMode[fan] = readByte(kFAN_PWM_CTRL_EXT_REGS[fan]);
        if (fan < kFAN_MAIN_CTRL_OUTPUTS)
            fanDefaultMainCtrlEnabled[fan] = (readByte(kFAN_MAIN_CTRL_REG) & (1 << fan)) != 0;
        fanRestoreRequired[fan] = true;
    }
    if (fan < kFAN_MAIN_CTRL_OUTPUTS && !fanDefaultMainCtrlEnabled[fan])
        writeByte(kFAN_MAIN_CTRL_REG, (readByte(kFAN_MAIN_CTRL_REG) | (1 << fan)));
    writeByte(pwmCtrlRegs[fan], (fanDefaultControlMode[fan] & 0x7F));
    writeByte(kFAN_PWM_CTRL_EXT_REGS[fan], thr);
}

// 0.7.6 (FR-S4): LibreHardwareMonitor RestoreDefaultFanPwmControl(): only for outputs that
// were overridden, and the FAN_MAIN_CTRL bit is flipped back only if it differs from the
// saved value. The old code double-XORed the bit on every call (a no-op that never put the
// bit back) and also touched bits 3/4, which are not fan enables.
void ISSuperIOIT86XXEFamily::setDefaultFanControl(int fan)
{
    if (fan < 0 || fan >= activeFansOnSystem)
        return;
    if (!fanRestoreRequired[fan])
        return;
    writeByte(pwmCtrlRegs[fan], fanDefaultControlMode[fan]);
    if (fan < kFAN_MAIN_CTRL_OUTPUTS)
    {
        uint8_t value = readByte(kFAN_MAIN_CTRL_REG);
        bool isEnabled = (value & (1 << fan)) != 0;
        if (isEnabled != fanDefaultMainCtrlEnabled[fan])
            writeByte(kFAN_MAIN_CTRL_REG, (uint8_t)(value ^ (1 << fan)));
    }
    writeByte(kFAN_PWM_CTRL_EXT_REGS[fan], fanDefaultExtControlMode[fan]);
    fanRestoreRequired[fan] = false;
}
