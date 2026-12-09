//
//  ProcessorModel.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 3/3/20.
//

import Cocoa


class ProcessorModel {
    static let shared = ProcessorModel()
    
    private var connect: io_connect_t = 0
    
    private var cachedMetric : [Float] = []
    private var numberOfCores : Int = 0
    private var lastMLoad : Double = 0
    
    private var PStateDef : [UInt64] = []
    private var PStateCur : Int = 0
    private var instructionDelta : [UInt64] = []
    private var loadIndex : [Float] = []
    private var PStateDefClock : [Float] = []
    
    var systemConfig : [String : String] = [:]
    
    var AMDRyzenCPUPowerManagementVersion : String = ""
    var cpuidBasic : [UInt64] = []
    var boardValid = false
    var boardName : String = NSLocalizedString("Unknown", comment: "Placeholder shown when the motherboard name is not available")
    var boardVendor : String = NSLocalizedString("Unknown", comment: "Placeholder shown when the motherboard vendor is not available")

    /// Whether the shared instance finished initializing.
    /// The termination handler uses this to avoid touching the lazily initialized
    /// singleton, which would re-enter its own dispatch_once while it is still running.
    static var isInitialized : Bool { return initialized }
    private static var initialized = false

    /// Oldest kext version whose user client API this app is able to talk to.
    /// Anything newer than this stays compatible, so bumping the kext version
    /// does not lock the app out.
    private static let minimumCompatibleVersion = "0.6.3"

    /// Newest kext version this app was built and tested against.
    /// Only used to tell the user that a newer kext is available.
    /// Injected at build time from the AMDRYZEN_KEXT_VERSION build setting so that
    /// bumping the kext version does not require editing this file.
    private static let latestKnownVersion: String = {
        if let injected = Bundle.main.object(
            forInfoDictionaryKey: "LatestKnownAMDRyzenCPUPowerManagementVersion") as? String,
            !injected.isEmpty {
            return injected
        }
        return "0.7.6"
    }()

    private static func versionComponents(_ version : String) -> [Int] {
        version.split(separator: ".").map { Int($0) ?? 0 }
    }

    private static func compareVersions(_ lhs : String, _ rhs : String) -> ComparisonResult {
        let l = versionComponents(lhs)
        let r = versionComponents(rhs)
        for index in 0..<max(l.count, r.count) {
            let lv = index < l.count ? l[index] : 0
            let rv = index < r.count ? r[index] : 0
            if lv != rv {
                return lv < rv ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }

    private static func isCompatibleVersion(_ version : String) -> Bool {
        return compareVersions(version, minimumCompatibleVersion) != .orderedAscending
    }

    init() {
        if !initDriver() {
            alertAndQuit(title: NSLocalizedString("AMDRyzenCPUPowerManagement Not Found",
                                                  comment: "Alert title shown when the AMDRyzenCPUPowerManagement driver is not loaded"),
                         message: NSLocalizedString("Please download AMDRyzenCPUPowerManagement from the release page.",
                                                    comment: "Alert message shown when the AMDRyzenCPUPowerManagement driver is not loaded"))
            return
        }

        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 0

        let maxStrLength = 16
        var outputStr: [CChar] = [CChar](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = maxStrLength
        let versionRes = IOConnectCallMethod(connect, 8, nil, 0, nil, 0,
                                             &scalerOut, &outputCount,
                                             &outputStr, &outputStrCount)
        // 0.7.6 (FR-A1): An empty or unterminated reply used to crash here
        // (0...-1 range, or String(cString:) reading past the buffer).
        AMDRyzenCPUPowerManagementVersion = versionRes == KERN_SUCCESS
            ? Self.decodeCString(outputStr, count: outputStrCount) : String()
        
        // The app talks to the kext through its user client API, which only changes when
        // the kext makes a breaking change. Comparing versions numerically means bumping
        // the kext version no longer locks the app out.
        if !Self.isCompatibleVersion(AMDRyzenCPUPowerManagementVersion) {
            alertAndQuit(title: NSLocalizedString("AMDRyzenCPUPowerManagement Version Incompatible",
                                                  comment: "Alert title shown when the loaded driver version is too old"),
                         message: String(format: NSLocalizedString("Your AMDRyzenCPUPowerManagement version is %@, which is outdated and no longer API compatible. Please use the latest version and start this application again.",
                                                                 comment: "Alert message shown when the loaded driver version is too old"),
                                         AMDRyzenCPUPowerManagementVersion))
            return
        }
        
        if Self.compareVersions(AMDRyzenCPUPowerManagementVersion, Self.latestKnownVersion) == .orderedAscending {
            alertDontQuit(message: NSLocalizedString("There are updates available for AMDRyzenCPUPowerManagement. Update to the latest version for more feature and stability.",
                                                     comment: "Alert message shown when a newer driver version exists"))
        }
        
        loadCPUID()
        loadBaseBoardInfo()
        loadMetric()
        loadSystemConfig()
        loadPStateDef()
        loadPStateDefClock()
        
        
        if numberOfCores < 1{
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Error reading CPU data.", comment: "Alert title shown when the driver reports incorrect CPU data")
            alert.informativeText = NSLocalizedString("This application can not be launched due to AMDRyzenCPUPowerManagement is reporting incorrect data.", comment: "Alert message shown when the driver reports incorrect CPU data")
            alert.alertStyle = .critical
            alert.addButton(withTitle: NSLocalizedString("Quit", comment: "Button title to quit the application"))
            alert.runModal()
            NSApplication.shared.terminate(self)
        }
        
        // 0.7.6 (FR-A4): The support-check upload (system configuration POSTed to
        // bot1.spinach.wtf without asking) was removed together with the SMC chip report.
        Self.initialized = true
    }
    
    func initDriver() -> Bool {
        let serviceObject = IOServiceGetMatchingService(kIOMasterPortDefault,
                                                        IOServiceMatching("AMDRyzenCPUPowerManagement"))
        if serviceObject == 0 {
            return false
        }
        
        let status = IOServiceOpen(serviceObject, mach_task_self_, 0, &connect)
        // 0.7.6 (FR-A1): The matching service reference was never released.
        IOObjectRelease(serviceObject)
        
        return status == KERN_SUCCESS
    }
    
    /// Decode a C string from a fixed buffer without reading past `count` bytes,
    /// whether or not the driver NUL-terminated it.
    static func decodeCString(_ buffer : [CChar], count : Int) -> String {
        let limit = max(0, min(count, buffer.count))
        let bytes = buffer[0..<limit].prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
    
    /// Per-core frequencies from a metric array laid out as [power, temperature, P-state, f0, f1, ...].
    func coreFrequencies(from metric : [Float]) -> [Float] {
        guard metric.count > 3 else { return [] }
        let end = min(metric.count, 3 + numberOfCores)
        return end > 3 ? Array(metric[3..<end]) : []
    }
    
    func closeDriver() {
        if connect == 0 { return }
        IOServiceClose(connect)
        connect = 0
    }
    
    func alertAndQuit(title : String, message : String){
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: "Button title to quit the application"))
        alert.addButton(withTitle: NSLocalizedString("Quit and Download", comment: "Button title to quit the application and open the download page"))
        let res = alert.runModal()
        
        if res == .alertSecondButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://github.com/XChikuX/SMCAMDProcessor/releases")!)
        }
        
        NSApplication.shared.terminate(self)
    }
    
    func alertDontQuit(message : String){
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Kext Update Available", comment: "Alert title shown when a newer driver version exists")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Later", comment: "Button title to dismiss the update alert"))
        alert.addButton(withTitle: NSLocalizedString("Download", comment: "Button title to open the download page"))
        let res = alert.runModal()
        
        if res == .alertSecondButtonReturn {
            NSWorkspace.shared.open(URL(string: "https://github.com/XChikuX/SMCAMDProcessor/releases")!)
        }
    }
    
    func kernelGetFloats(count : Int, selector : UInt32) -> [Float] {
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1

        let maxStrLength = count //MaxCpu + 3
        var outputStr: [Float] = [Float](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = 4/*sizeof(float)*/ * maxStrLength
        let res = IOConnectCallMethod(connect, selector, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)
        
        // 0.7.6 (FR-A2): Return a zero-filled array of the requested size on failure.
        // Callers index the result directly, so an empty array crashed the app
        // whenever a call failed (driver busy, privilege denied, no device).
        if res != KERN_SUCCESS {
            return [Float](repeating: 0, count: count)
        }
        
        return outputStr
    }
    
    func kernelGetUInt64(count : Int, selector : UInt32) -> [UInt64] {
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1

        let maxStrLength = count //MaxCpu + 3
        var outputStr: [UInt64] = [UInt64](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = 8/*sizeof(uint64_t)*/ * maxStrLength
        let res = IOConnectCallMethod(connect, selector, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)
        
        if res != KERN_SUCCESS {
            return [UInt64](repeating: 0, count: count)
        }
        
        return outputStr
    }
    
    /// Like kernelGetUInt64, but also reports the call result (for selectors that can be
    /// refused, such as the Super I/O probe).
    func kernelGetUInt64WithResult(count : Int, selector : UInt32) -> ([UInt64], kern_return_t) {
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1
        var outputStr: [UInt64] = [UInt64](repeating: 0, count: count)
        var outputStrCount: Int = 8 * count
        let res = IOConnectCallMethod(connect, selector, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)
        if res != KERN_SUCCESS {
            return ([UInt64](repeating: 0, count: count), res)
        }
        return (outputStr, res)
    }
    
    func kernelGetString(selector : UInt32, args : [UInt64]) -> String {
        
        var argcpy = args
        var outbuffersize = 16
        var outputStr: [CChar] = [CChar](repeating: 0, count: outbuffersize)
        
        var res = IOConnectCallMethod(connect, selector, &argcpy, UInt32(args.count), nil, 0,
                                      nil, nil,
                                      &outputStr, &outbuffersize)
        
        if res == MIG_ARRAY_TOO_LARGE{
            outputStr = [CChar](repeating: 0, count: max(outbuffersize, 1))
            outbuffersize = outputStr.count
            res = IOConnectCallMethod(connect, selector, &argcpy, UInt32(args.count), nil, 0,
                                      nil, nil,
                                      &outputStr, &outbuffersize)
        }
        // 0.7.6 (FR-A1): Check the retry's result too, and decode within the buffer.
        if res != KERN_SUCCESS {
            return String()
        }
        
        return Self.decodeCString(outputStr, count: outbuffersize)
    }
    
    func kernelSetUInt64(selector : UInt32, args : [UInt64]) -> Bool {
        return kernelSetUInt64WithResult(selector: selector, args: args) == KERN_SUCCESS
    }
    
    func kernelSetUInt64WithResult(selector : UInt32, args : [UInt64]) -> kern_return_t {
        var argcpy = args
        return IOConnectCallMethod(connect, selector, &argcpy, UInt32(args.count), nil, 0,
                                   nil, nil,
                                   nil, nil)
    }
    
    private func loadMetric(){
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1

        let maxStrLength = 67 //MaxCpu + 3
        var outputStr: [Float] = [Float](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = 4/*sizeof(float)*/ * maxStrLength
        let res = IOConnectCallMethod(connect, 4, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)
        
        if res != KERN_SUCCESS {
            return
        }
        
        // 0.7.6 (FR-A2): Clamp the core count the driver reports to the buffer size.
        numberOfCores = max(0, min(Int(scalerOut), maxStrLength - 3))
        cachedMetric = Array(outputStr[0..<(numberOfCores + 3)])
        PStateCur = Int(outputStr[2])
        
        
        lastMLoad = NSDate().timeIntervalSince1970
    }
    
    private func loadLoadIndex(){
        guard numberOfCores > 0 else { loadIndex = []; return }
        loadIndex = kernelGetFloats(count: numberOfCores, selector: 6)
    }
    
    private func loadPStateDef(){

        PStateDef = kernelGetUInt64(count: 8, selector: 0)
        
    }
    
    private func loadCPUID(){
        cpuidBasic = kernelGetUInt64(count: 8, selector: 7)
    }
    
    private func loadBaseBoardInfo(){
        var scalerOut: [UInt64] = [UInt64](repeating: 0, count: 1)
        var outputCount: UInt32 = 1

        let maxStrLength = 128
        var outputStr: [CChar] = [CChar](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = maxStrLength
        let res = IOConnectCallMethod(connect, 16, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)
        
        // 0.7.6 (FR-A1): Each 64-byte field can be unterminated (a 64-character string),
        // which String(cString:) read past.
        if res == KERN_SUCCESS && scalerOut[0] == 1 && outputStrCount >= 128 {
            boardValid = true
            boardVendor = Self.decodeCString(Array(outputStr[0..<64]), count: 64)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: .controlCharacters)
            boardName = Self.decodeCString(Array(outputStr[64..<128]), count: 64)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: .controlCharacters)
        }
        
    }
    
    private func loadPStateDefClock(){
        PStateDefClock = kernelGetFloats(count: 10, selector: 1)
    }
    
    func refreshPStateDef() {
        loadPStateDef()
        loadPStateDefClock()
    }
    
    func getHPCpus() -> Int{
        let o = kernelGetUInt64(count: 1, selector: 17)
        return Int(o[0])
    }
    
    // 0.7.6 (FR-A3): The setters report the driver's answer. Changing CPB, PPM, LPM or the
    // P-state now needs administrator rights or the user's approval in the driver's dialog,
    // so a refusal has to reach the UI instead of being dropped.
    @discardableResult
    func setPState(state : Int) -> kern_return_t {
        return kernelSetUInt64WithResult(selector: 10, args: [UInt64(state)])
    }
    
    func getPState() -> Int {
        return PStateCur
    }
    
    func getPStateDef() -> [UInt64]{
        return PStateDef
    }
    
    /// The P-states the firmware defined (frequency and divisor set), including a state the
    /// firmware ships disabled: 0.7.7 lists the 2640 MHz step of the G14 and the Power Tool
    /// enables it when it is chosen.
    func getValidPStateIndexes() -> [Int] {
        return PStateDef.enumerated().compactMap { index, definition in
            let valid = (definition & 0xff) != 0 && ((definition >> 8) & 0x3f) != 0
            return valid ? index : nil
        }
    }

    /// Whether the enable bit of a state's definition is set (read on CPU 0).
    func isPStateEnabled(_ index: Int) -> Bool {
        guard PStateDef.indices.contains(index) else { return false }
        return PStateDef[index] & 0x8000000000000000 != 0
    }

    func getValidPStateClocks() -> [Float] {
        return getValidPStateIndexes().compactMap { index in
            index < PStateDefClock.count ? PStateDefClock[index] : nil
        }
    }
    
    func getMetric(forced : Bool) -> [Float] {
        if forced || (NSDate().timeIntervalSince1970 - lastMLoad >= 1.0) {
            loadMetric()
        }
        return cachedMetric
    }
    
    func getNumOfCore() -> Int {
        return numberOfCores
    }
    
    func getLoadIndex() -> [Float] {
        loadLoadIndex()
        return loadIndex
    }
    
    func getCPB() -> [Bool] {
        let o = kernelGetUInt64(count: 2, selector: 11)
        return o.map{ $0 == 0 ? false : true }
    }
    
    @discardableResult
    func setCPB(enabled : Bool) -> kern_return_t {
        return kernelSetUInt64WithResult(selector: 12, args: [UInt64(enabled ? 1 : 0)])
    }
    
    func getPPM() -> Bool {
        let o = kernelGetUInt64(count: 2, selector: 13)
        return o[0] == 0 ? false : true
    }
    
    @discardableResult
    func setPPM(enabled : Bool) -> kern_return_t {
        return kernelSetUInt64WithResult(selector: 14, args: [UInt64(enabled ? 1 : 0)])
    }
    
    func getLPM() -> Bool {
        let o = kernelGetUInt64(count: 1, selector: 18)
        return o[0] == 0 ? false : true
    }
    
    @discardableResult
    func setLPM(enabled : Bool) -> kern_return_t {
        return kernelSetUInt64WithResult(selector: 19, args: [UInt64(enabled ? 1 : 0)])
    }
    
    func getInstructionDelta() -> [UInt64]{
        let o = kernelGetUInt64(count: 1, selector: 5)
        return [o[0]]
    }
    
    func setPState(def : [UInt64]) -> Int{
        if def.count != 8 {
            return -1
        }
        
        var input: [UInt64] = def
        let res = IOConnectCallMethod(connect, 15, &input, 8, nil, 0,
                                      nil, nil,
                                      nil, nil)
        
        
        if res != KERN_SUCCESS {
            return Int(res)
        }
        
        loadPStateDef()
        loadPStateDefClock()
        return 0
    }
    
    static func sysctlString(key : String) -> String {
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var machine = [CChar](repeating: 0,  count: size)
        sysctlbyname(key, &machine, &size, nil, 0)
        return String(cString: machine)
    }
    
    static func sysctlInt64(key : String) -> Int64 {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.size
        sysctlbyname(key, &v, &size, nil, 0)
        return v
    }
    
    func loadSystemConfig() {
        systemConfig["ver"] = AMDRyzenCPUPowerManagementVersion
        systemConfig["cpu"] = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        systemConfig["os"] = ProcessorModel.sysctlString(key: "kern.osproductversion")
        systemConfig["mem"] = "\(Int(ProcessorModel.sysctlInt64(key: "hw.memsize") / 1024 / 1024))"
        
        
        let paths = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
        if let path = paths.last,
           let dictionary = try? FileManager.default.attributesOfFileSystem(forPath: path) {
            if let size = dictionary[FileAttributeKey.systemSize] as? NSNumber {
                systemConfig["rs"] = "\(Int(Int(truncating: size) / 1024 / 1024))"
            }
        }
        
        if boardValid {
            systemConfig["mb"] = "\(boardName) \(boardVendor)"
        }
        
        systemConfig["gpu"] = NSLocalizedString("Unknown", comment: "Placeholder shown when the GPU model is not available")
        
        var iter : io_iterator_t = 0
        let err = IOServiceGetMatchingServices(kIOMasterPortDefault,
                                               IOServiceMatching("IOPCIDevice"), &iter)
        if err != kIOReturnSuccess {return}
        // 0.7.6 (FR-A1): Release the iterator and every entry (all leaked before), and do
        // not force-unwrap a model string that is not ASCII.
        defer { IOObjectRelease(iter) }
        while true {
            let reg = IOIteratorNext(iter)
            if reg == 0 { break}
            defer { IOObjectRelease(reg) }
            var serviceDictionary : Unmanaged<CFMutableDictionary>?
            let e = IORegistryEntryCreateCFProperties(reg, &serviceDictionary, kCFAllocatorDefault, .zero)
            
            if e != kIOReturnSuccess {continue}
            if let dic : NSDictionary = serviceDictionary?.takeRetainedValue(){
                if let type = dic.object(forKey: "IOName") as? String {
                    if type != "display" {continue}
                    
                    if let model = dic.object(forKey: "model") as? Data,
                       let name = String(data: model, encoding: .ascii) {
                        systemConfig["gpu"] = name
                            .trimmingCharacters(in: .controlCharacters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
    }
}
