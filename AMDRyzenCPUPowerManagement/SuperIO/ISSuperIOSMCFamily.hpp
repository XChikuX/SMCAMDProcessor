//
//  ISSuperIOSMCFamily.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach on 5/17/20.
//

#ifndef ISSuperIOSMCFamily_hpp
#define ISSuperIOSMCFamily_hpp

// 0.7.6 (FR-S1): Abstract interface. The methods were declared virtual but never defined
// (an undefined base vtable that only linked because the optimizer dropped its use), and the
// class had no virtual destructor although stop() deletes the driver through this base type.
class ISSuperIOSMCFamily {

    
public:
    virtual ~ISSuperIOSMCFamily() {}
    
    virtual int getNumberOfFans() = 0;
    virtual const char *getReadableStringForFan(int fan) = 0;
    
    virtual uint32_t getRPMForFan(int fan) = 0;
    virtual bool getFanAutoControlMode(int fan) = 0;
    virtual uint8_t getFanThrottle(int fan) = 0;
    
    virtual void updateFanRPMS() = 0;
    virtual void updateFanControl() = 0;
    
    virtual void overrideFanControl(int fan, uint8_t thr) = 0;
    virtual void setDefaultFanControl(int fan) = 0;
    

};

#endif /* ISSuperIOSMCFamily_hpp */
