//
//  PrivilegedHelper.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-H2): A small root helper so that changing the CPU speed step, the battery charge
//  limit and the fan profile does not ask for a password every time. It is this app's own
//  executable, copied to /Library/PrivilegedHelperTools and started by launchd as
//  "--apg-helper"; it is installed once, after the user approves a single administrator prompt.
//
//  The helper listens on a Unix socket and understands a fixed list of commands (below), each
//  checked again here. Only root and the user logged in at the console may talk to it. It is
//  never a general command runner. Core Performance Boost is deliberately not on the list:
//  the app asks for the password for that one each time.
//
//    PING
//    ASMC <KEY> <hex>      AsusSMC write; KEY is ASCL, FCST, FGST or GPUC (the dGPU switch)
//                          and the value is validated
//    FAN <profile>         apply a fan profile (auto, silent, balanced, turbo) and keep it
//    PSTATE <0-7>          select a P-state
//    ENABLEPSTATE <0-7>    set the enable bit of a P-state the firmware left disabled
//    PPM <0|1>             automatic speed adjustment
//    LPM <0|1>             low power mode
//
//  The helper also applies the stored fan profile when it starts (at boot) and after wake, so
//  the right curve is in place even when the app is not running.
//
//  0.7.7 (FR-H3): The app keeps using an installed helper as long as it speaks the current
//  `protocolVersion` (PING answers "OK pong <version>"), so rebuilding or updating the app
//  does not ask for the administrator password again. Bump `protocolVersion` whenever the
//  helper's behaviour changes (its commands, the fan policy or the fan keeper): only then is
//  the user asked to update it.
//

import Cocoa
import IOKit

enum PrivilegedHelper {
    static let label = "wtf.spinach.apg-helper"
    static let toolPath = "/Library/PrivilegedHelperTools/" + label
    static let plistPath = "/Library/LaunchDaemons/" + label + ".plist"
    static let socketPath = "/var/run/" + label + ".sock"
    static let policyPath = "/var/db/" + label + ".fan"
    static let flag = "--apg-helper"
    /// 1: helpers from before versioning (PING answered "OK pong").
    /// 2: AsusSMC's curves are written unchanged, without the app's tail (FR-AS9).
    /// 3: ASMC accepts GPUC, the dGPU switch of AsusSMC 1.4.7 (FR-AS10).
    static let protocolVersion = 3

    enum Reply {
        case ok(String)
        case refused(String)
        case unavailable
    }

    // MARK: - App side

    private static var userDeclined = false
    /// The running helper's protocol version, once asked; nil until then or when none answers.
    private static var checkedVersion: Int?

    /// The protocol version of the helper that is running: nil when none answers, 1 for a
    /// helper from before versioning.
    private static func runningVersion() -> Int? {
        guard case .ok(let text) = request("PING", timeout: 2) else { return nil }
        let words = text.split(separator: " ")
        return words.count >= 2 ? (Int(words[1]) ?? 1) : 1
    }

    /// Sends one command. Installs (or updates) the helper first when needed, after asking.
    /// `.unavailable` means the helper could not be used: the caller falls back to its own
    /// way of asking for privileges.
    static func send(_ line: String) -> Reply {
        let running = checkedVersion ?? runningVersion()
        checkedVersion = running
        // 0.7.7 (FR-H3): A helper that speaks this version is used as it is, even when this
        // app was rebuilt since it was installed: no new password prompt.
        if let running = running, running >= protocolVersion {
            let reply = request(line)
            if case .unavailable = reply { checkedVersion = nil } else { return reply }
        }
        if !userDeclined, install() {
            checkedVersion = nil
            for _ in 0..<20 {
                let reply = request(line)
                if case .unavailable = reply { Thread.sleep(forTimeInterval: 0.25) } else { return reply }
            }
            return .unavailable
        }
        // Update declined: an older helper still runs the same commands.
        if running != nil {
            let reply = request(line)
            if case .unavailable = reply {} else { return reply }
        }
        return .unavailable
    }

    /// 0.7.7 (FR-AS10): Sends one command only to a helper of this version that is already
    /// running: never installs it and never asks for a password. For reads the user did not ask
    /// for. Socket calls only (no shared state), so it may run off the main thread.
    static func sendIfRunning(_ line: String) -> Reply {
        guard let running = runningVersion(), running >= protocolVersion else { return .unavailable }
        return request(line)
    }

    private static func makeAddress() -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, byte) in bytes.enumerated() where i < raw.count { raw[i] = UInt8(bitPattern: byte) }
        }
        return address
    }

    static func request(_ line: String, timeout: Int = 20) -> Reply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var address = makeAddress()
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return .unavailable }
        let payload = Array((line + "\n").utf8)
        guard write(fd, payload, payload.count) == payload.count else { return .unavailable }
        var response = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 512)
        while response.count < 4096 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            response += chunk[0..<n]
            if response.last == 10 { break }
        }
        let text = String(decoding: response, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("OK") { return .ok(String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)) }
        if text.hasPrefix("ERR") { return .refused(String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)) }
        return .unavailable
    }

    /// Asks once, then installs with the standard administrator prompt.
    private static func install() -> Bool {
        let update = FileManager.default.fileExists(atPath: toolPath)
        let alert = NSAlert()
        alert.messageText = update
            ? NSLocalizedString("Update the AMD Power Gadget helper?", comment: "Helper install alert title (update)")
            : NSLocalizedString("Set up the AMD Power Gadget helper?", comment: "Helper install alert title")
        alert.informativeText = NSLocalizedString("""
        This needs your administrator password once. Later versions of the app ask again only when the helper itself changes.

        The helper lets AMD Power Gadget change the CPU speed step, the battery charge limit and the fan profile without asking for the password every time. It also applies the fan profile at startup. It runs only those commands and only for the user who is logged in.

        Remove it later with: sudo launchctl bootout system/wtf.spinach.apg-helper; sudo rm /Library/LaunchDaemons/wtf.spinach.apg-helper.plist /Library/PrivilegedHelperTools/wtf.spinach.apg-helper
        """, comment: "Helper install alert message")
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("Set Up", comment: "Button installing the helper"))
        alert.addButton(withTitle: NSLocalizedString("Not Now", comment: "Button declining the helper"))
        guard alert.runModal() == .alertFirstButtonReturn else {
            userDeclined = true
            return false
        }
        guard let executable = Bundle.main.executablePath else { return false }

        func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>Label</key><string>\(label)</string><key>ProgramArguments</key><array><string>\(toolPath)</string><string>\(flag)</string></array><key>RunAtLoad</key><true/><key>KeepAlive</key><true/></dict></plist>"
        let steps = [
            "set -e",
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            "/bin/cp -f \(shellQuote(executable)) \(shellQuote(toolPath + ".new"))",
            "/usr/bin/xattr -c \(shellQuote(toolPath + ".new")) || true",
            "/usr/sbin/chown root:wheel \(shellQuote(toolPath + ".new"))",
            "/bin/chmod 755 \(shellQuote(toolPath + ".new"))",
            "/bin/mv -f \(shellQuote(toolPath + ".new")) \(shellQuote(toolPath))",
            "/usr/bin/printf '%s' \(shellQuote(plist)) > \(shellQuote(plistPath))",
            "/usr/sbin/chown root:wheel \(shellQuote(plistPath))",
            "/bin/chmod 644 \(shellQuote(plistPath))",
            "/bin/launchctl bootout system/\(label) 2>/dev/null || true",
            "/bin/launchctl bootstrap system \(shellQuote(plistPath))"
        ]
        let prompt = NSLocalizedString("AMD Power Gadget wants to set up its helper.", comment: "Administrator prompt for installing the helper")
        func appleScriptString(_ text: String) -> String {
            return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\")
                              .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let source = "do shell script \(appleScriptString(steps.joined(separator: "; "))) with prompt \(appleScriptString(prompt)) with administrator privileges"
        guard let script = NSAppleScript(source: source) else { return false }
        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        if let error = errorInfo {
            if (error[NSAppleScript.errorNumber] as? Int) != -128 {
                let failure = NSAlert()
                failure.messageText = NSLocalizedString("The helper could not be set up.", comment: "Helper install failure title")
                failure.informativeText = (error[NSAppleScript.errorMessage] as? String) ?? ""
                failure.alertStyle = .warning
                failure.runModal()
            }
            userDeclined = true
            return false
        }
        return true
    }
}

// MARK: - Direct driver access (runs as root, in the helper and in the one-shot CPB write)

/// A minimal connection to AMDRyzenCPUPowerManagement's user client, without any UI.
final class KextClient {
    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AMDRyzenCPUPowerManagement"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    func set(selector: UInt32, _ arguments: [UInt64]) -> kern_return_t {
        var input = arguments
        return IOConnectCallMethod(connection, selector, &input, UInt32(input.count), nil, 0, nil, nil, nil, nil)
    }

    func readUInt64(selector: UInt32, count: Int) -> [UInt64]? {
        var output = [UInt64](repeating: 0, count: count)
        var size = count * MemoryLayout<UInt64>.size
        var scalar: UInt64 = 0
        var scalarCount: UInt32 = 1
        let result = IOConnectCallMethod(connection, selector, nil, 0, nil, 0, &scalar, &scalarCount, &output, &size)
        return result == KERN_SUCCESS ? output : nil
    }
}

/// The root side of the CPB toggle: `AMD Power Gadget --apg-cpu-write cpb <0|1>`, run through
/// the administrator prompt each time (Core Performance Boost is not a helper command).
enum PrivilegedCPUWrite {
    static let flag = "--apg-cpu-write"

    static func runIfRequested(_ arguments: [String]) -> Int32? {
        guard arguments.count >= 2, arguments[1] == flag else { return nil }
        guard arguments.count == 4, arguments[2] == "cpb", ["0", "1"].contains(arguments[3]) else {
            FileHandle.standardError.write(Data("invalid arguments\n".utf8))
            return 2
        }
        guard let client = KextClient() else {
            FileHandle.standardError.write(Data("cannot open AMDRyzenCPUPowerManagement\n".utf8))
            return 1
        }
        let result = client.set(selector: 12, [arguments[3] == "1" ? 1 : 0])
        if result != KERN_SUCCESS {
            FileHandle.standardError.write(Data(String(format: "the driver returned 0x%08X\n", UInt32(bitPattern: result)).utf8))
            return 1
        }
        return 0
    }

    /// Runs on the main thread (NSAppleScript); blocks while the password prompt is up.
    static func setCPB(enabled: Bool) -> AsusSMC.Outcome {
        return AsusSMCPrivilegedWrite.runElevated(arguments: [flag, "cpb", enabled ? "1" : "0"],
                                                  prompt: enabled
                                                    ? NSLocalizedString("AMD Power Gadget wants to turn Core Performance Boost on.", comment: "Administrator prompt for turning CPB on")
                                                    : NSLocalizedString("AMD Power Gadget wants to turn Core Performance Boost off.", comment: "Administrator prompt for turning CPB off"))
    }
}

// MARK: - The daemon

enum HelperDaemon {
    private static let smcLock = NSLock()

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let socketPath = PrivilegedHelper.socketPath
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { exit(1) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, byte) in bytes.enumerated() where i < raw.count { raw[i] = UInt8(bitPattern: byte) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else { exit(1) }
        // Anyone may connect; the peer's user id is checked for every connection.
        chmod(socketPath, 0o666)

        startFanKeeper()

        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            handle(client)
            close(client)
        }
    }

    private static func isAuthorized(_ client: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0 else { return false }
        if uid == 0 { return true }
        var info = stat()
        guard stat("/dev/console", &info) == 0, info.st_uid != 0 else { return false }
        return uid == info.st_uid
    }

    private static func handle(_ client: Int32) {
        func reply(_ text: String) {
            let bytes = Array((text + "\n").utf8)
            _ = write(client, bytes, bytes.count)
        }
        guard isAuthorized(client) else { reply("ERR not authorized"); return }
        var request = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 128)
        while request.count < 256 {
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { break }
            request += chunk[0..<n]
            if request.contains(10) { break }
        }
        let line = String(decoding: request, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let words = line.split(separator: " ").map(String.init)
        guard let command = words.first else { reply("ERR empty request"); return }
        switch command {
        case "PING":
            reply("OK pong \(PrivilegedHelper.protocolVersion)")
        case "ASMC":
            guard words.count == 3, let data = AsusSMCPrivilegedWrite.decodeHex(words[2]) else { reply("ERR bad arguments"); return }
            smcLock.lock(); defer { smcLock.unlock() }
            let result = AsusSMCPrivilegedWrite.perform(key: words[1], data: data)
            reply(result.status == 0 ? "OK" : "ERR " + result.message)
        case "FAN":
            guard words.count == 2, let profile = AsusFanProfile(rawValue: words[1]) else { reply("ERR bad profile"); return }
            let outcome = applyFanProfile(profile, remember: true)
            reply(outcome.failed == 0 && outcome.written > 0 ? "OK \(outcome.written)" : "ERR fan curves: \(outcome.written) written, \(outcome.failed) failed")
        case "PSTATE", "ENABLEPSTATE", "PPM", "LPM":
            guard words.count == 2, let value = UInt64(words[1]) else { reply("ERR bad arguments"); return }
            guard let kext = KextClient() else { reply("ERR driver not found"); return }
            let result = cpuCommand(command, value, kext)
            reply(result == KERN_SUCCESS ? "OK" : String(format: "ERR the driver returned 0x%08X", UInt32(bitPattern: result)))
        default:
            reply("ERR unknown command")
        }
    }

    private static func cpuCommand(_ command: String, _ value: UInt64, _ kext: KextClient) -> kern_return_t {
        switch command {
        case "PSTATE":
            return value < 8 ? kext.set(selector: 10, [value]) : kIOReturnBadArgument
        case "PPM":
            return value <= 1 ? kext.set(selector: 14, [value]) : kIOReturnBadArgument
        case "LPM":
            return value <= 1 ? kext.set(selector: 19, [value]) : kIOReturnBadArgument
        default:   // ENABLEPSTATE
            guard value < 8, var definitions = kext.readUInt64(selector: 0, count: 8) else { return kIOReturnBadArgument }
            // Only a state the firmware defined (frequency and divisor set) can be enabled.
            let definition = definitions[Int(value)]
            guard (definition & 0xff) != 0, ((definition >> 8) & 0x3f) != 0 else { return kIOReturnBadArgument }
            if definition & (1 << 63) != 0 { return KERN_SUCCESS }
            definitions[Int(value)] = definition | (1 << 63)
            return kext.set(selector: 15, definitions)
        }
    }

    // MARK: Fan profile

    private static func storedProfile() -> AsusFanProfile {
        guard let text = try? String(contentsOfFile: PrivilegedHelper.policyPath, encoding: .utf8),
              let profile = AsusFanProfile(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .auto }
        return profile
    }

    /// 0.7.7 (FR-AS8): The profile the live CPU settings call for (CPB -> Turbo, Automatic
    /// Speed Adjustment -> Auto, a manual step -> its profile), read from the driver. Falls
    /// back to the stored profile when the driver cannot be read.
    private static func liveProfile() -> (profile: AsusFanProfile, base: AsusFanMode) {
        guard let kext = KextClient(),
              let cpb = kext.readUInt64(selector: 11, count: 2),
              let ppm = kext.readUInt64(selector: 13, count: 1),
              let ctl = kext.readUInt64(selector: 9, count: 1),
              let defs = kext.readUInt64(selector: 0, count: 8) else {
            let stored = storedProfile()
            return (stored, stored.baseMode)
        }
        var indexes: [Int] = []
        var clocks: [Float] = []
        for (i, d) in defs.enumerated() {
            let fid = d & 0xff, dfs = (d >> 8) & 0x3f
            guard fid != 0, dfs != 0 else { continue }
            indexes.append(i)
            clocks.append(Float(fid) / Float(dfs) * 200)
        }
        return AsusFanPolicy.resolve(boostEnabled: cpb[1] != 0, automatic: ppm[0] != 0,
                                     pState: Int(ctl[0] & 0x7), pStateIndexes: indexes, pStateClocks: clocks)
    }

    @discardableResult
    private static func applyFanProfile(_ profile: AsusFanProfile, base: AsusFanMode? = nil,
                                        remember: Bool) -> (written: Int, failed: Int) {
        smcLock.lock(); defer { smcLock.unlock() }
        guard let smc = AppleSMCConnection() else { return (0, 1) }
        let outcome = AsusFanPolicy.apply(profile, base: base, asus: AsusSMC.shared) { fan, curve in
            guard curve.validationError == nil, smc.write(fan.curveWriteKey, curve.bytes) == .ok else { return false }
            return smc.read(fan.curveWriteKey) == curve.bytes
        }
        if remember && outcome.written > 0 {
            try? Data(profile.rawValue.utf8).write(to: URL(fileURLWithPath: PrivilegedHelper.policyPath), options: .atomic)
            chmod(PrivilegedHelper.policyPath, 0o644)
        }
        return outcome
    }

    /// Applies the profile the CPU settings call for once AsusSMC is up, and again after wake.
    private static func startFanKeeper() {
        Thread.detachNewThread {
            var attempts = 0
            var done = false
            var last = Date()
            while true {
                Thread.sleep(forTimeInterval: 5)
                let now = Date()
                if now.timeIntervalSince(last) > 30 { done = false; attempts = 0 }   // slept
                last = now
                guard !done, attempts < 60 else { continue }
                attempts += 1
                let live = liveProfile()
                let outcome = applyFanProfile(live.profile, base: live.base, remember: false)
                done = outcome.written > 0 && outcome.failed == 0
            }
        }
    }
}
