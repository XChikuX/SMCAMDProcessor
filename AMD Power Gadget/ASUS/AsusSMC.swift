//
//  AsusSMC.swift
//  AMD Power Gadget
//
//  0.7.6 (FR-AS1): Support for ASUS laptops running AsusSMC.kext (hieplpvip/AsusSMC with the
//  "wmifix" patches). AsusSMC is a VirtualSMC plugin; it publishes these SMC keys:
//    ASCL  ui8, read/write  battery charge limit in percent. Writing 60, 80 or 100 sends it
//          to the EC (WMI DEVS 0x00120057); reading returns the last value sent since boot,
//          0 if none (the firmware cannot report it). Patch "wmifix2" and newer.
//    F0Ac / F1Ac  fpe2, read  CPU / GPU fan speed in rpm (EC method TACH). F1Ac exists only
//          when the second fan was spinning when the kext started.
//    FC0R / FC1R / FC2R  16 bytes, read  the CPU fan curve the firmware holds for Balanced,
//          Silent and Turbo, in that order (the order the firmware call expects, not the
//          thermal-policy numbering): 8 temperatures (C) then 8 fan duties (percent). Every
//          read is a WMI call (DSTS 0x00110024), so they are read on demand, never polled.
//    FCST  16 bytes, read/write  writing sends a custom curve to the EC (DEVS 0x00110024 ->
//          EC0.SUFC). It carries no mode: the EC keeps using it until the thermal policy is
//          written again (Fn+F5), then returns to that mode's firmware curve. Reading returns
//          the last curve written since boot (zeros if none); the EC cannot read it back.
//    FG0R / FG1R / FG2R / FGST  the same for the GPU fan (WMI device 0x00110025).
//          Each fan's four curve keys exist only when the kext's boot probe of that fan's
//          curve succeeded. Patch "wmifix3" (AsusSMC 1.4.3) and newer.
//  The kext refuses a curve that is empty, decreases in either row, or whose hottest point is
//  above 100 C or under 60 %. Reads work for any user. AppleSMC refuses writes from processes
//  that are not root (kIOReturnNotPrivileged), so writes go through AsusSMCPrivilegedWrite.
//

import Cocoa
import IOKit

/// One fan curve: 8 (temperature, duty) points, stored the way the kext packs them.
struct AsusFanCurve: Equatable {
    static let pointCount = 8
    /// The kext's own limits for the hottest point (AsusSMC::setFanCurve).
    static let minimumHottestDuty: UInt8 = 60
    static let maximumHottestTemperature: UInt8 = 100

    var temperatures: [UInt8]   // degrees C
    var duties: [UInt8]         // percent of maximum fan speed

    init(temperatures: [UInt8], duties: [UInt8]) {
        self.temperatures = temperatures
        self.duties = duties
    }

    init?(bytes: [UInt8]) {
        guard bytes.count >= 16 else { return nil }
        temperatures = Array(bytes[0..<8])
        duties = Array(bytes[8..<16])
    }

    var bytes: [UInt8] { temperatures + duties }

    /// True for the all-zero value FCST reads before any curve was written.
    var isEmpty: Bool { bytes.allSatisfy { $0 == 0 } }

    /// The same rules the kext enforces (AsusSMC::setFanCurve), so a refusal can be explained
    /// before asking for a password. nil when the curve is acceptable.
    var validationError: String? {
        guard temperatures.count == Self.pointCount, duties.count == Self.pointCount else {
            return NSLocalizedString("A fan curve has exactly 8 points.", comment: "Fan curve validation error")
        }
        for i in 0..<Self.pointCount where duties[i] > 100 {
            return String(format: NSLocalizedString("Point %d: the fan duty must be 100 %% or less.", comment: "Fan curve validation error"), i + 1)
        }
        for i in 1..<Self.pointCount {
            if temperatures[i] < temperatures[i - 1] {
                return String(format: NSLocalizedString("Point %d: temperatures must not decrease from one point to the next.", comment: "Fan curve validation error"), i + 1)
            }
            if duties[i] < duties[i - 1] {
                return String(format: NSLocalizedString("Point %d: fan duties must not decrease from one point to the next.", comment: "Fan curve validation error"), i + 1)
            }
        }
        if temperatures[Self.pointCount - 1] > Self.maximumHottestTemperature {
            return String(format: NSLocalizedString("The hottest point must be at %d °C or lower.", comment: "Fan curve validation error"), Int(Self.maximumHottestTemperature))
        }
        if duties[Self.pointCount - 1] < Self.minimumHottestDuty {
            return String(format: NSLocalizedString("The hottest point must run the fan at %d %% or more.", comment: "Fan curve validation error"), Int(Self.minimumHottestDuty))
        }
        return nil
    }
}

/// The fans AsusSMC can publish a curve for.
enum AsusFan: Int, CaseIterable {
    case cpu = 0
    case gpu = 1

    /// Read keys of the firmware curves, indexed by AsusFanMode.
    var modeCurveKeys: [String] { self == .cpu ? ["FC0R", "FC1R", "FC2R"] : ["FG0R", "FG1R", "FG2R"] }
    /// Write key; reading it returns the last curve written since boot.
    var curveWriteKey: String { self == .cpu ? "FCST" : "FGST" }
    var speedKey: String { self == .cpu ? "F0Ac" : "F1Ac" }

    var name: String {
        self == .cpu ? NSLocalizedString("CPU Fan", comment: "ASUS fan name")
                     : NSLocalizedString("GPU Fan", comment: "ASUS fan name")
    }
}

/// The firmware curve slots, in the order of the FC0R/FC1R/FC2R keys (the argument order of
/// the firmware call, which differs from the thermal-policy numbering).
enum AsusFanMode: Int, CaseIterable {
    case balanced = 0
    case silent = 1
    case turbo = 2

    var name: String {
        switch self {
        case .balanced: return NSLocalizedString("Balanced", comment: "ASUS fan mode")
        case .silent: return NSLocalizedString("Silent", comment: "ASUS fan mode")
        case .turbo: return NSLocalizedString("Turbo", comment: "ASUS fan mode")
        }
    }

    /// The word of the helper command line ("FAN auto <word>"). Not localized: the app and
    /// the helper must agree on it regardless of the UI language.
    var word: String {
        switch self {
        case .balanced: return "balanced"
        case .silent: return "silent"
        case .turbo: return "turbo"
        }
    }

    static func fromWord(_ word: String) -> AsusFanMode? {
        return allCases.first { $0.word == word.lowercased() }
    }
}

/// Minimal AppleSMC user-client access (selector 2, the classic SMC key-data request).
final class AppleSMCConnection {
    // SMCKeyData layout (80 bytes), offsets checked against the C definition used by
    // asuscharge.c / asusfan.c. A raw buffer is used because Swift does not lay out nested
    // structs with C padding.
    private static let structSize = 80
    private static let offKey = 0
    private static let offDataSize = 28
    private static let offDataType = 32
    private static let offResult = 40
    private static let offData8 = 42
    private static let offBytes = 48
    private static let cmdReadBytes: UInt8 = 5
    private static let cmdWriteBytes: UInt8 = 6
    private static let cmdReadKeyInfo: UInt8 = 9

    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    static func keyCode(_ key: String) -> UInt32? {
        let scalars = Array(key.utf8)
        guard scalars.count == 4 else { return nil }
        return scalars.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private func call(_ input: [UInt8]) -> (kern_return_t, [UInt8]) {
        var output = [UInt8](repeating: 0, count: Self.structSize)
        var outputSize = Self.structSize
        let result = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(connection, 2, inPtr.baseAddress, Self.structSize,
                                          outPtr.baseAddress, &outputSize)
            }
        }
        return (result, output)
    }

    private static func request(key: UInt32, command: UInt8, size: UInt32 = 0, data: [UInt8] = []) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: structSize)
        withUnsafeBytes(of: key) { buffer.replaceSubrange(offKey..<offKey + 4, with: $0) }
        withUnsafeBytes(of: size) { buffer.replaceSubrange(offDataSize..<offDataSize + 4, with: $0) }
        buffer[offData8] = command
        for (i, byte) in data.prefix(32).enumerated() { buffer[offBytes + i] = byte }
        return buffer
    }

    // Host byte order (x86_64: little endian), as the kernel fills the struct.
    private static func readUInt32(_ buffer: [UInt8], at offset: Int) -> UInt32 {
        return UInt32(buffer[offset]) | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16) | (UInt32(buffer[offset + 3]) << 24)
    }

    /// Size of a key in bytes, nil when the key does not exist.
    func keySize(_ key: String) -> Int? {
        guard let code = Self.keyCode(key) else { return nil }
        let (result, output) = call(Self.request(key: code, command: Self.cmdReadKeyInfo))
        guard result == KERN_SUCCESS, output[Self.offResult] == 0 else { return nil }
        let size = Int(Self.readUInt32(output, at: Self.offDataSize))
        return size > 0 && size <= 32 ? size : nil
    }

    func read(_ key: String) -> [UInt8]? {
        guard let code = Self.keyCode(key), let size = keySize(key) else { return nil }
        let (result, output) = call(Self.request(key: code, command: Self.cmdReadBytes, size: UInt32(size)))
        guard result == KERN_SUCCESS, output[Self.offResult] == 0 else { return nil }
        return Array(output[Self.offBytes..<Self.offBytes + size])
    }

    enum WriteResult: Equatable {
        case ok
        case notPrivileged          // AppleSMC: the caller is not root
        case refused(UInt8)         // the SMC (here: the AsusSMC kext) rejected the value
        case failed(kern_return_t)
    }

    func write(_ key: String, _ data: [UInt8]) -> WriteResult {
        guard let code = Self.keyCode(key), !data.isEmpty, data.count <= 32 else { return .failed(kIOReturnBadArgument) }
        let (result, output) = call(Self.request(key: code, command: Self.cmdWriteBytes,
                                                 size: UInt32(data.count), data: data))
        if result == kIOReturnNotPrivileged || result == kIOReturnNotPermitted { return .notPrivileged }
        guard result == KERN_SUCCESS else { return .failed(result) }
        return output[Self.offResult] == 0 ? .ok : .refused(output[Self.offResult])
    }
}

/// Detection of AsusSMC and access to its keys.
final class AsusSMC {
    static let shared = AsusSMC()

    static let keyChargeLimit = "ASCL"
    static let keyCPUTemperature = "TC0C"   // published by SMCAMDProcessor (this project)
    static let allowedChargeLimits: [UInt8] = [60, 80, 100]

    private(set) var isLoaded = false
    private(set) var version: String?
    private(set) var patch: String?
    private(set) var hasChargeLimit = false
    /// Fans whose curve keys exist (the kext's boot probe of that fan succeeded).
    private(set) var curveFans: [AsusFan] = []
    var hasFanCurve: Bool { !curveFans.isEmpty }

    private init() {
        refresh()
    }

    /// Re-read the registry and the key list (cheap: key-info requests only, no firmware calls).
    func refresh() {
        let service = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AsusSMC"))
        isLoaded = service != 0
        version = nil
        patch = nil
        if service != 0 {
            version = IORegistryEntryCreateCFProperty(service, "AsusSMC-Version" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            patch = IORegistryEntryCreateCFProperty(service, "AsusSMC-Patch" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            IOObjectRelease(service)
        }
        let smc = isLoaded ? AppleSMCConnection() : nil
        hasChargeLimit = smc?.keySize(Self.keyChargeLimit) == 1
        curveFans = AsusFan.allCases.filter { fan in
            smc?.keySize(fan.modeCurveKeys[0]) == 16 && smc?.keySize(fan.curveWriteKey) == 16
        }
    }

    var description: String {
        var text = "AsusSMC " + (version ?? "?")
        if let patch = patch { text += " (\(patch))" }
        return text
    }

    /// The number in the patch name ("wmifix3" -> 3), nil when there is none.
    var patchLevel: Int? {
        guard let patch = patch, patch.hasPrefix("wmifix") else { return nil }
        return Int(patch.dropFirst("wmifix".count))
    }

    /// The charge limit AsusSMC holds; 0 when none was set since boot. AsusSMC 1.4.4 and newer
    /// count a limit from the boot argument or the battery toggle as well; 1.4.3 and older only
    /// report values written through the key.
    func readChargeLimit() -> UInt8? {
        return AppleSMCConnection()?.read(Self.keyChargeLimit)?.first
    }

    /// The firmware curve of a mode. Each call is a WMI call.
    func readModeCurve(_ fan: AsusFan, _ mode: AsusFanMode) -> AsusFanCurve? {
        guard curveFans.contains(fan),
              let bytes = AppleSMCConnection()?.read(fan.modeCurveKeys[mode.rawValue]) else { return nil }
        return AsusFanCurve(bytes: bytes)
    }

    /// The last curve written through AsusSMC since boot, nil when none.
    func readLastWrittenCurve(_ fan: AsusFan) -> AsusFanCurve? {
        guard curveFans.contains(fan),
              let bytes = AppleSMCConnection()?.read(fan.curveWriteKey),
              let curve = AsusFanCurve(bytes: bytes), !curve.isEmpty else { return nil }
        return curve
    }

    /// 0.7.7 (FR-AS7): AsusSMC 1.4.4 (wmifix4) reports real rpm in F0Ac/F1Ac. 1.4.3 and older
    /// reported the raw ACPI TACH value, where a smaller number is a faster fan; the rpm is
    /// 2,156,250 / TACH. Newer kexts must not be converted again. A zero or an implausibly high
    /// speed (the tach signal degrades near standstill) is not shown.
    static let implausibleRPM = 9000

    func rpm(fromKeyValue value: Int) -> Int? {
        guard value > 0 else { return nil }
        let rpm = (patchLevel ?? 0) >= 4 || !isTachScaleKnown ? value : 2_156_250 / value
        return rpm > 0 && rpm <= Self.implausibleRPM ? rpm : nil
    }

    /// Only a "wmifix" patch below 4 reports raw TACH values; anything else (a later version,
    /// or a name this app does not know) is treated as already in rpm.
    private var isTachScaleKnown: Bool { patchLevel != nil }

    struct LiveReadings {
        var cpuTemperature: Double?     // degrees C
        var fanSpeeds: [AsusFan: Int] = [:]   // rpm, only fans whose key exists
    }

    /// Fan speeds and CPU temperature. Cheap (the kext returns cached values, no firmware
    /// call), so it can be polled.
    func readLiveReadings() -> LiveReadings {
        var readings = LiveReadings()
        guard isLoaded, let smc = AppleSMCConnection() else { return readings }
        for fan in AsusFan.allCases {
            // fpe2: big-endian unsigned 16-bit with 2 fraction bits.
            if let b = smc.read(fan.speedKey), b.count == 2 {
                let value = (Int(b[0]) << 8 | Int(b[1])) >> 2
                if let rpm = rpm(fromKeyValue: value) { readings.fanSpeeds[fan] = rpm }
            }
        }
        // sp78: big-endian signed 16-bit with 8 fraction bits.
        if let b = smc.read(Self.keyCPUTemperature), b.count == 2 {
            readings.cpuTemperature = Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256
        }
        return readings
    }

    enum Outcome {
        case ok
        case cancelled
        case failed(String)
    }

    func setChargeLimit(_ percent: UInt8) -> Outcome {
        guard Self.allowedChargeLimits.contains(percent) else {
            return .failed(NSLocalizedString("Only 60, 80 or 100 % can be set.", comment: "Charge limit validation error"))
        }
        return write(key: Self.keyChargeLimit, data: [percent],
                     prompt: String(format: NSLocalizedString("AMD Power Gadget wants to set the battery charge limit to %d %%.", comment: "Administrator prompt for changing the charge limit"), Int(percent)))
    }

    func setFanCurve(_ curve: AsusFanCurve, for fan: AsusFan) -> Outcome {
        guard curveFans.contains(fan) else {
            return .failed(NSLocalizedString("AsusSMC has no curve keys for this fan.", comment: "AsusSMC write error"))
        }
        if let error = curve.validationError { return .failed(error) }
        let prompt = fan == .cpu
            ? NSLocalizedString("AMD Power Gadget wants to change the CPU fan curve.", comment: "Administrator prompt for changing the fan curve")
            : NSLocalizedString("AMD Power Gadget wants to change the GPU fan curve.", comment: "Administrator prompt for changing the fan curve")
        return write(key: fan.curveWriteKey, data: curve.bytes, prompt: prompt)
    }

    private func write(key: String, data: [UInt8], prompt: String) -> Outcome {
        guard let smc = AppleSMCConnection() else {
            return .failed(NSLocalizedString("The SMC could not be opened.", comment: "AsusSMC write error"))
        }
        switch smc.write(key, data) {
        case .ok:
            return .ok      // running as root
        case .refused:
            return .failed(NSLocalizedString("AsusSMC or the firmware refused the value.", comment: "AsusSMC write error"))
        case .failed(let code):
            return .failed(String(format: NSLocalizedString("The SMC returned error 0x%08X.", comment: "AsusSMC write error"), UInt32(bitPattern: code)))
        case .notPrivileged:
            // 0.7.7 (FR-H2): The helper writes without a prompt once it is installed.
            switch PrivilegedHelper.send("ASMC \(key) \(AsusSMCPrivilegedWrite.encodeHex(data))") {
            case .ok:
                return .ok
            case .refused(let message):
                return .failed(message)
            case .unavailable:
                return AsusSMCPrivilegedWrite.runElevated(key: key, data: data, prompt: prompt)
            }
        }
    }
}

/// 0.7.6 (FR-AS2): Writes that need root. The app re-runs its own executable through the
/// standard administrator prompt (AppleScript "do shell script ... with administrator
/// privileges"); main.swift sends that copy here before any UI starts. The elevated path
/// accepts only the AsusSMC write keys (ASCL, FCST, FGST) and only values the kext itself
/// would accept.
enum AsusSMCPrivilegedWrite {
    static let flag = "--apg-asussmc-write"

    /// Called from main.swift. Returns the exit status when the arguments ask for an
    /// elevated write, nil for a normal launch.
    static func runIfRequested(_ arguments: [String]) -> Int32? {
        guard arguments.count >= 2, arguments[1] == flag else { return nil }
        guard arguments.count == 4, let data = decodeHex(arguments[3]) else {
            FileHandle.standardError.write(Data("invalid arguments\n".utf8))
            return 2
        }
        let result = perform(key: arguments[2], data: data)
        if result.status != 0 {
            FileHandle.standardError.write(Data((result.message + "\n").utf8))
        }
        return result.status
    }

    /// Validates and writes one AsusSMC key. Must run as root. Used by the elevated
    /// one-shot copy and by the helper; status 0 is success.
    static func perform(key: String, data: [UInt8]) -> (status: Int32, message: String) {
        switch key {
        case AsusSMC.keyChargeLimit:
            guard data.count == 1, AsusSMC.allowedChargeLimits.contains(data[0]) else {
                return (2, "charge limit must be 60, 80 or 100")
            }
        case AsusFan.cpu.curveWriteKey, AsusFan.gpu.curveWriteKey:
            guard data.count == 16, let curve = AsusFanCurve(bytes: data), curve.validationError == nil else {
                return (2, "invalid fan curve")
            }
        default:
            return (2, "unsupported key")
        }
        guard let smc = AppleSMCConnection() else { return (1, "cannot open the SMC") }
        switch smc.write(key, data) {
        case .ok:
            break
        case .notPrivileged:
            return (1, "not running as root")
        case .refused(let code):
            return (1, String(format: "AsusSMC refused the value (SMC result 0x%02X)", code))
        case .failed(let code):
            return (1, String(format: "SMC write failed (0x%08X)", UInt32(bitPattern: code)))
        }
        // Every allowed key reads back what was written last.
        guard smc.read(key) == data else { return (1, "the value did not stick") }
        return (0, "")
    }

    static func encodeHex(_ data: [UInt8]) -> String {
        return data.map { String(format: "%02x", $0) }.joined()
    }

    static func decodeHex(_ text: String) -> [UInt8]? {
        let chars = Array(text.utf8)
        guard !chars.isEmpty, chars.count % 2 == 0, chars.count <= 64 else { return nil }
        var result: [UInt8] = []
        var index = 0
        while index < chars.count {
            guard let pair = UInt8(String(decoding: chars[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
            result.append(pair)
            index += 2
        }
        return result
    }

    /// Runs on the main thread (NSAppleScript); blocks while the password prompt is up.
    static func runElevated(key: String, data: [UInt8], prompt: String) -> AsusSMC.Outcome {
        return runElevated(arguments: [flag, key, encodeHex(data)], prompt: prompt)
    }

    /// Runs this executable with `arguments` as root. The arguments are fixed words and hex
    /// payloads checked by the receiving copy; they are single-quoted for the shell anyway.
    static func runElevated(arguments: [String], prompt: String) -> AsusSMC.Outcome {
        guard let executable = Bundle.main.executablePath else {
            return .failed(NSLocalizedString("The application executable was not found.", comment: "AsusSMC write error"))
        }
        func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = ([executable] + arguments).map(shellQuote).joined(separator: " ")
        func appleScriptString(_ text: String) -> String {
            return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
                              .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let source = "do shell script \(appleScriptString(command)) with prompt \(appleScriptString(prompt)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else {
            return .failed(NSLocalizedString("The administrator request could not be created.", comment: "AsusSMC write error"))
        }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        guard let error = errorInfo else { return .ok }
        if (error[NSAppleScript.errorNumber] as? Int) == -128 {   // userCanceledErr
            return .cancelled
        }
        let message = (error[NSAppleScript.errorMessage] as? String) ?? NSLocalizedString("The change failed.", comment: "AsusSMC write error")
        return .failed(message)
    }
}
