//
//  ISSuperIOIT86XXEFamily.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by Maurice on 25.05.20.
//

#ifndef ISSuperIOIT86XXEFamily_hpp
#define ISSuperIOIT86XXEFamily_hpp

#include <IOKit/IOLib.h>

#include <architecture/i386/pio.h>

#include "ISLPCPort.h"
#include "ISSuperIOSMCFamily.hpp"

#define CHIP_IT8688E 0x8688
#define CHIP_IT8686E 0x8686
#define CHIP_IT8665E 0x8665

#define IT86XXE_MAX_NUMFAN 5

#define CHIP_ENVIRONMENT_CONTROLLER_LDN 0x04
#define CHIP_GPIO_LDN 0x07

#define CHIP_ADDR_REG_OFFSET 0x05
#define CHIP_DAT_REG_OFFSET 0x06

class ISSuperIOIT86XXEFamily : public ISSuperIOSMCFamily
{

  public:
    static constexpr const char* kFAN_READABLE_STRS[] = {
        "CPU Fan",
        "System 1 Fan",
        "System 2 Fan",
        "PCH Fan",
        "CPU OPT Fan",
    };

    static ISSuperIOIT86XXEFamily* getDevice(uint16_t* chipIntel);

    ISSuperIOIT86XXEFamily(int psel, uint16_t addr, uint16_t chipIntel);

    int fanRPMs[IT86XXE_MAX_NUMFAN]{};
    // 0.7.6 (FR-S4): Mode and duty are separate (LibreHardwareMonitor IT87XX.Update():
    // PWM_CTRL bit 7 = automatic, EXT register = software duty). The old code used the EXT
    // value for both, so any non-zero duty was reported as "automatic".
    uint8_t fanControlMode[IT86XXE_MAX_NUMFAN]{};
    uint8_t fanThrottles[IT86XXE_MAX_NUMFAN]{};

    int activeFansOnSystem = 0;

    int getNumberOfFans() override;
    const char* getReadableStringForFan(int fan) override;

    uint32_t getRPMForFan(int fan) override;
    bool getFanAutoControlMode(int fan) override;
    uint8_t getFanThrottle(int fan) override;

    void updateFanRPMS() override;
    void updateFanControl() override;

    void overrideFanControl(int fan, uint8_t thr) override;
    void setDefaultFanControl(int fan) override;

  private:
    static constexpr uint16_t kFAN_MAIN_CTRL_REG = 0x13;
    static constexpr uint16_t kFAN_RPM_REGS[] = {0x0d, 0x0e, 0x0f, 0x80, 0x82};
    static constexpr uint16_t kFAN_RPM_EXT_REGS[] = {0x18, 0x19, 0x1a, 0x81, 0x83};
    static constexpr uint16_t kFAN_PWM_CTRL_REGS[] = {0x15, 0x16, 0x17, 0x7f, 0xa7};
    // 0.7.6 (FR-S4): IT8665E uses other PWM control registers for outputs 4 and 5
    // (LibreHardwareMonitor IT87XX.cs FAN_PWM_CTRL_REG).
    static constexpr uint16_t kFAN_PWM_CTRL_REGS_8665[] = {0x15, 0x16, 0x17, 0x1e, 0x1f};
    // Only outputs 0-2 have an enable bit in FAN_MAIN_CTRL (0x13).
    static constexpr int kFAN_MAIN_CTRL_OUTPUTS = 3;
    
    const uint16_t *pwmCtrlRegs = kFAN_PWM_CTRL_REGS;
    static constexpr uint16_t kFAN_PWM_CTRL_EXT_REGS[] = {0x63, 0x6b, 0x73, 0x7b, 0xa3};

    int lpcPortSel = 0;

    uint16_t chipAddr = 0;
    // 0.7.6 (FR-S4): Saved before the first override (LibreHardwareMonitor
    // SaveDefaultFanPwmControl), restored only for outputs that were overridden.
    uint8_t fanDefaultControlMode[IT86XXE_MAX_NUMFAN]{};
    uint8_t fanDefaultExtControlMode[IT86XXE_MAX_NUMFAN]{};
    bool fanDefaultMainCtrlEnabled[IT86XXE_MAX_NUMFAN]{};
    bool fanRestoreRequired[IT86XXE_MAX_NUMFAN]{};

    uint8_t readByte(uint16_t addr);
    uint16_t readWord(uint16_t addr);

    void writeByte(uint16_t addr, uint8_t val);
};

#endif /* ISSuperIOIT86XXE_hpp */
