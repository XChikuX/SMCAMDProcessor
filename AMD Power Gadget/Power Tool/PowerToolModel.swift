//
//  PowerToolModel.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A12): State and actions of the main window, moved out of the old storyboard
//  controller so the SwiftUI views can observe them. The driver and helper calls, the order
//  they run in and the fan-profile rules are the same as before (FR-A3, FR-A5, FR-H2,
//  FR-AS5, FR-AS8, FR-AS9): only the presentation changed.
//
//  Sampling: per-core bars every 250 ms; labels, history and fans once a second.
//

import Foundation
import IOKit
import Observation

@Observable
final class PowerToolModel {

    // MARK: - Types

    struct SpeedStep: Identifiable, Hashable {
        let position: Int      // position in the valid-state list (what the old control sent)
        let pState: Int        // P-state index the driver uses
        let clock: Float       // MHz
        var id: Int { pState }
    }

    /// 0.7.7 (FR-A12): `frequency` and `load` are smoothed (a short moving average over the
    /// 4 Hz samples), so the bars move steadily instead of jumping with every reading; `peak` is
    /// the highest recent frequency, held briefly and then falling, like a level meter.
    struct Core: Identifiable, Equatable {
        let id: Int
        let frequency: Float   // MHz, smoothed
        let load: Float        // 0...1, smoothed
        let peak: Float        // MHz, held peak
    }

    struct Point: Identifiable {
        let id: Int            // sample number, unique within a series
        let time: Double       // seconds since the window opened
        let value: Double
    }

    struct Series: Identifiable {
        let id: String
        let name: String
        var points: [Point] = []
    }

    struct InfoRow: Identifiable {
        let id: String
        let label: String
        let value: String
    }

    struct Alert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    enum FanReading {
        case asus([AsusFan])
        case superIO
    }

    /// Samples the graphs keep (one a second), as in the original GraphView. The oldest sits
    /// just off the left edge of the graph.
    static let maxHistoryPoints = 31

    // MARK: - Observed state

    private(set) var steps: [SpeedStep] = []
    /// P-state of the selected step; nil while Automatic Speed Adjustment is on.
    private(set) var selectedPState: Int?
    private(set) var automatic = false
    private(set) var lowPower = false
    private(set) var cpbSupported = false
    private(set) var cpbEnabled = false

    private(set) var cores: [Core] = []
    private(set) var peakFrequency: Float = 0          // MHz, highest core over the last second
    private(set) var instructionsPerSecond: UInt64 = 0
    private(set) var temperature: Double?
    /// 0.7.7 (FR-A13): The discrete GPU's temperature, from its driver; nil without one.
    private(set) var gpuTemperature: Double?
    private(set) var power: Double?
    private(set) var meanFrequency: Double?
    private(set) var maxFrequency: Double?

    private(set) var frequencyHistory = [Series(id: "max", name: NSLocalizedString("Max", comment: "Frequency series: fastest core")),
                                         Series(id: "avg", name: NSLocalizedString("Average", comment: "Frequency series: mean of all cores"))]
    /// CPU, then GPU when the GPU driver reports a temperature.
    private(set) var temperatureHistory = [Series(id: "temp", name: NSLocalizedString("CPU", comment: "Temperature series: processor"))]
    private(set) var powerHistory = Series(id: "power", name: NSLocalizedString("Power", comment: "Title of the power graph"))
    private(set) var fanHistory: [Series] = []
    private(set) var fanSummary = " "

    private(set) var systemInfo: [InfoRow] = []
    private(set) var processorName = ""
    private(set) var boardValid = true

    private(set) var fanProfileAvailable = false
    private(set) var fanProfileTitle = ""
    private(set) var fanProfileLocked = false

    var alert: Alert?

    // MARK: - Private

    private let processor = ProcessorModel.shared
    private let fanModes = FanModeController()
    private let fanReading: FanReading
    private var superIOFanCount: Int?
    private var timer: Timer?
    private var visible = true
    private let start = Date.timeIntervalSinceReferenceDate
    private var tick = 0
    private var sampleNumber = 0
    /// 0.7.7 (FR-A12): Everything read during one second. The history and the readings are
    /// that second's averages (and maximum), not one instant reading taken at the second
    /// boundary, which made the graphs jagged.
    private struct Window {
        var samples = 0
        var temperature = 0.0         // sum
        var power = 0.0               // sum
        var powerSamples = 0
        var meanFrequency = 0.0       // sum of the per-sample core average
        var fastestFrequency = 0.0    // sum of the per-sample fastest core
        var peakFrequency: Float = 0  // fastest core seen in the second
        var instructions: UInt64 = 0
    }
    private var window = Window()
    private var smoothedFrequency: [Float] = []
    private var smoothedLoad: [Float] = []
    private var peaks: [Float] = []
    private var peakHold: [Int] = []
    /// Weight of a new 4 Hz sample in the moving average (time constant about half a second).
    private static let smoothing: Float = 0.45
    /// A peak is held for a second, then falls 150 MHz per tick.
    private static let peakHoldTicks = 4
    private static let peakFallPerTick: Float = 150
    private var lastFanSpeeds: [Int] = []
    private var fanUnchangedSince: Double?
    private var lastHelperMessage: String?
    private static let tickInterval = 0.25

    init() {
        if AsusSMC.shared.isLoaded {
            let smc = AppleSMCConnection()
            fanReading = .asus(AsusFan.allCases.filter { smc?.keySize($0.speedKey) == 2 })
        } else {
            fanReading = .superIO
        }
        switch fanReading {
        case .asus(let fans):
            fanHistory = fans.map { Series(id: "fan\($0.rawValue)", name: Self.fanName($0)) }
            if fans.isEmpty { fanSummary = NSLocalizedString("No fan sensor", comment: "Fan graph label when no fan speed can be read") }
        case .superIO:
            fanHistory = [Series(id: "fan", name: NSLocalizedString("Fastest fan", comment: "Fan series: fastest Super I/O fan"))]
        }

        if Self.readGPUTemperature() != nil {
            temperatureHistory.append(Series(id: "gpuTemp", name: NSLocalizedString("GPU", comment: "Temperature series: discrete GPU")))
        }

        buildSystemInfo()
        updatePStates()
        updateCPB()
        updateAutomatic()
        refreshFanContext(apply: false)
        sampleCores()
        sampleSecond()
    }

    // MARK: - Timer

    /// 0.7.7 (FR-A12): 4 Hz while the window is visible; once a second (history only, no
    /// core bars) while it is hidden or covered, so the graphs stay continuous without
    /// redrawing a window nobody sees. The tolerance lets macOS coalesce the wake-ups.
    func startSampling() {
        guard timer == nil else { return }
        let interval = visible ? Self.tickInterval : 1
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.onTick() }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func setVisible(_ isVisible: Bool) {
        guard isVisible != visible else { return }
        visible = isVisible
        tick = 0
        if timer != nil {
            stopSampling()
            startSampling()
        }
    }

    func stopSampling() {
        timer?.invalidate()
        timer = nil
    }

    private func onTick() {
        guard visible else {
            sampleCores(publish: false)
            sampleSecond()
            updatePStates()
            return
        }
        sampleCores()
        tick += 1
        if tick >= Int(1 / Self.tickInterval) {
            tick = 0
            sampleSecond()
            // 0.7.6 (FR-A5): The P-state table is re-read once per second, not every tick.
            updatePStates()
        }
    }

    private func sampleCores(publish: Bool = true) {
        let metric = processor.getMetric(forced: true)
        let load = processor.getLoadIndex()
        let instructions = processor.getInstructionDelta().reduce(0, &+)
        // 0.7.6 (FR-A2): Short or empty replies are tolerated.
        let frequencies = processor.coreFrequencies(from: metric)
        guard !frequencies.isEmpty else { return }

        window.samples += 1
        let fastest = frequencies.max() ?? 0
        window.peakFrequency = max(window.peakFrequency, fastest)
        window.fastestFrequency += Double(fastest)
        window.meanFrequency += Double(frequencies.reduce(0, +)) / Double(frequencies.count)
        window.temperature += Double(metric[1])
        let watts = Double(metric[0])
        if watts >= 0, watts < 1000 {
            window.power += watts
            window.powerSamples += 1
        }
        window.instructions = window.instructions &+ instructions

        guard publish else { return }
        let count = frequencies.count
        if smoothedFrequency.count != count {
            smoothedFrequency = frequencies
            smoothedLoad = (0..<count).map { load.indices.contains($0) ? min(max(load[$0], 0), 1) : 0 }
            peaks = frequencies
            peakHold = Array(repeating: Self.peakHoldTicks, count: count)
        }
        var newCores: [Core] = []
        newCores.reserveCapacity(count)
        for index in 0..<count {
            let rawLoad = load.indices.contains(index) ? min(max(load[index], 0), 1) : 0
            smoothedFrequency[index] += Self.smoothing * (frequencies[index] - smoothedFrequency[index])
            smoothedLoad[index] += Self.smoothing * (rawLoad - smoothedLoad[index])
            if smoothedFrequency[index] >= peaks[index] {
                peaks[index] = smoothedFrequency[index]
                peakHold[index] = Self.peakHoldTicks
            } else if peakHold[index] > 0 {
                peakHold[index] -= 1
            } else {
                peaks[index] = max(smoothedFrequency[index], peaks[index] - Self.peakFallPerTick)
            }
            newCores.append(Core(id: index, frequency: smoothedFrequency[index], load: smoothedLoad[index], peak: peaks[index]))
        }
        if newCores != cores { cores = newCores }
    }

    private func sampleSecond() {
        let w = window
        window = Window()
        // 0.7.7 (FR-A12): Observed properties are written only when they change, so views
        // that read them are not redrawn for nothing.
        if peakFrequency != w.peakFrequency { peakFrequency = w.peakFrequency }
        if instructionsPerSecond != w.instructions { instructionsPerSecond = w.instructions }

        let time = Date.timeIntervalSinceReferenceDate - start
        sampleNumber += 1
        if w.samples > 0 {
            let samples = Double(w.samples)
            let celsius = w.temperature / samples
            let mean = w.meanFrequency / samples
            let fastest = w.fastestFrequency / samples
            if temperature != celsius { temperature = celsius }
            if meanFrequency != mean { meanFrequency = mean }
            if maxFrequency != fastest { maxFrequency = fastest }
            append(&frequencyHistory[0], fastest, time)
            append(&frequencyHistory[1], mean, time)
            append(&temperatureHistory[0], celsius, time)
            if w.powerSamples > 0 {
                let watts = w.power / Double(w.powerSamples)
                if power != watts { power = watts }
                append(&powerHistory, watts, time)
            }
        }
        sampleGPU(time: time)
        sampleFans(time: time)
    }

    // MARK: - GPU temperature

    /// 0.7.7 (FR-A13): Once a second. The reading disappears while the dGPU is off (Eco).
    private func sampleGPU(time: Double) {
        guard temperatureHistory.count > 1 else { return }
        let celsius = Self.readGPUTemperature()
        if gpuTemperature != celsius { gpuTemperature = celsius }
        if let celsius { append(&temperatureHistory[1], celsius, time) }
    }

    /// The GPU temperature the graphics driver publishes in IORegistry (an IOAccelerator's
    /// "PerformanceStatistics", key "Temperature(C)"), the hottest one when there are several.
    /// No root and no firmware call, so it is cheap; nil when no driver reports one.
    static func readGPUTemperature() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var hottest: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                  let value = (stats["Temperature(C)"] as? NSNumber)?.doubleValue,
                  value > 0, value < 150 else { continue }
            hottest = max(hottest ?? value, value)
        }
        return hottest
    }

    private func append(_ series: inout Series, _ value: Double, _ time: Double) {
        series.points.append(Point(id: sampleNumber, time: time, value: value))
        if series.points.count > Self.maxHistoryPoints {
            series.points.removeFirst(series.points.count - Self.maxHistoryPoints)
        }
    }

    private func sampleFans(time: Double) {
        switch fanReading {
        case .asus(let fans):
            guard !fans.isEmpty else { return }
            // A stopped fan reads 0 and is left out of fanSpeeds.
            let speeds = AsusSMC.shared.readLiveReadings().fanSpeeds
            var parts: [String] = []
            var rpms: [Int] = []
            for (index, fan) in fans.enumerated() where fanHistory.indices.contains(index) {
                let rpm = speeds[fan] ?? 0
                rpms.append(rpm)
                append(&fanHistory[index], Double(rpm), time)
                parts.append(String(format: NSLocalizedString("%@ %d rpm", comment: "Fan name and speed in the fan graph"), Self.fanName(fan), rpm))
            }
            // 0.7.7 (FR-A12): A spinning fan's tach reading always moves a little. When every
            // value stays exactly the same for a minute, the kext is serving a stale reading
            // (seen with AsusSMC 1.4.5); say so instead of drawing a flat line as if it were real.
            if rpms != lastFanSpeeds || rpms.allSatisfy({ $0 == 0 }) {
                lastFanSpeeds = rpms
                fanUnchangedSince = time
            }
            var summary = parts.joined(separator: "  ·  ")
            if let since = fanUnchangedSince, time - since >= 60 {
                summary += "  ·  " + String(format: NSLocalizedString("not updating for %d min", comment: "Fan graph label when the fan speed reading has not changed"), Int((time - since) / 60))
            }
            setFanSummary(summary)

        case .superIO:
            guard SystemMonitorViewController.superIOConnected else {
                setFanSummary(NSLocalizedString("Open SMC Fans to start reading fans", comment: "Fan graph label before the Super I/O chip has been found"))
                return
            }
            if superIOFanCount == nil {
                superIOFanCount = min(Int(processor.kernelGetUInt64(count: 1, selector: 91).first ?? 0), 32)
            }
            guard let count = superIOFanCount, count > 0, !fanHistory.isEmpty else {
                setFanSummary(NSLocalizedString("No fan sensor", comment: "Fan graph label when no fan speed can be read"))
                return
            }
            let rpms = processor.kernelGetUInt64(count: count, selector: 93).prefix(count)
            let fastest = Int(min(rpms.max() ?? 0, 100_000))
            append(&fanHistory[0], Double(fastest), time)
            setFanSummary(String(format: NSLocalizedString("Fastest of %d: %d rpm", comment: "Fan graph label for Super I/O fans"), count, fastest))
        }
    }

    private func setFanSummary(_ text: String) {
        if fanSummary != text { fanSummary = text }
    }

    private static func fanName(_ fan: AsusFan) -> String {
        fan == .cpu ? NSLocalizedString("CPU", comment: "Short CPU fan name") : NSLocalizedString("GPU", comment: "Short GPU fan name")
    }

    // MARK: - Reading driver state

    func updatePStates() {
        processor.refreshPStateDef()
        let clocks = processor.getValidPStateClocks()
        let indexes = processor.getValidPStateIndexes()
        let newSteps = zip(indexes, clocks).enumerated().map { position, pair in
            SpeedStep(position: position, pState: pair.0, clock: pair.1)
        }
        if newSteps != steps { steps = newSteps }
        let ppm = processor.getPPM()
        let current = processor.getPState()
        let selection: Int? = ppm ? nil : (indexes.contains(current) ? current : nil)
        if selection != selectedPState { selectedPState = selection }
        if ppm != automatic { automatic = ppm }
    }

    private func updateCPB() {
        let state = processor.getCPB()
        let supported = state.first ?? false, enabled = state.count > 1 ? state[1] : false
        if cpbSupported != supported { cpbSupported = supported }
        if cpbEnabled != enabled { cpbEnabled = enabled }
    }

    private func updateAutomatic() {
        let ppm = processor.getPPM(), lpm = processor.getLPM()
        if automatic != ppm { automatic = ppm }
        if lowPower != lpm { lowPower = lpm }
    }

    // MARK: - Actions

    /// 0.7.7 (FR-H2): CPU changes go through the root helper (no password after the one-time
    /// setup). When the helper cannot be used the direct driver call is tried, which may ask
    /// for approval in the driver's own dialog.
    private func privileged(_ command: String, _ value: Int, fallback: () -> kern_return_t) -> kern_return_t {
        switch PrivilegedHelper.send("\(command) \(value)") {
        case .ok:
            return KERN_SUCCESS
        case .refused(let message):
            lastHelperMessage = message
            return kIOReturnError
        case .unavailable:
            return fallback()
        }
    }

    /// Picks a manual speed step (turns Automatic Speed Adjustment off first).
    func select(_ step: SpeedStep) {
        let index = step.pState
        var result = privileged("PPM", 0, fallback: { processor.setPPM(enabled: false) })
        // 0.7.7: The firmware ships the 2640 MHz step disabled; choosing it enables it first.
        if result == KERN_SUCCESS && !processor.isPStateEnabled(index) {
            result = privileged("ENABLEPSTATE", index, fallback: {
                var definitions = processor.getPStateDef()
                guard definitions.indices.contains(index) else { return kIOReturnBadArgument }
                definitions[index] |= 0x8000000000000000
                let written = processor.setPState(def: definitions)
                return written == 0 ? KERN_SUCCESS : kern_return_t(truncatingIfNeeded: written)
            })
        }
        if result == KERN_SUCCESS {
            result = privileged("PSTATE", index, fallback: { processor.setPState(state: index) })
        }
        updateAutomatic()
        updatePStates()
        if result == KERN_SUCCESS {
            // The metric that carries the current state is read on the next tick.
            setFanContext(fanContext(selectedIndex: index), apply: true)
        }
        reportRefusal(result)
    }

    /// Automatic Speed Adjustment (the PPM switch).
    func setAutomatic(_ enabled: Bool) {
        let result = privileged("PPM", enabled ? 1 : 0, fallback: { processor.setPPM(enabled: enabled) })
        updateAutomatic()
        if result == KERN_SUCCESS {
            updatePStates()
            refreshFanContext(apply: true)
        }
        reportRefusal(result)
    }

    func setLowPower(_ enabled: Bool) {
        let result = privileged("LPM", enabled ? 1 : 0, fallback: { processor.setLPM(enabled: enabled) })
        updateAutomatic()
        reportRefusal(result)
    }

    func setBoost(_ enabled: Bool) {
        // Core Performance Boost always asks for the administrator password.
        switch PrivilegedCPUWrite.setCPB(enabled: enabled) {
        case .ok, .cancelled:
            break
        case .failed(let message):
            lastHelperMessage = message
            reportRefusal(kIOReturnError)
        }
        updateCPB()
        refreshFanContext(apply: true)
    }

    func reapplyFanProfile() {
        report(fanFailure: fanModes.reapply())
    }

    // MARK: - Fan profile

    /// The fan profile the CPU settings call for (see FanModeController).
    private func fanContext(selectedIndex: Int? = nil) -> FanModeController.Context {
        if processor.getCPB().count > 1 && processor.getCPB()[1] { return .boost }
        if processor.getPPM() { return .automatic }
        let index = selectedIndex ?? processor.getPState()
        let indexes = processor.getValidPStateIndexes()
        let clocks = processor.getValidPStateClocks()
        guard let position = indexes.firstIndex(of: index), clocks.indices.contains(position),
              let fastest = clocks.max(), let slowest = clocks.min(), fastest != slowest else {
            return .step(.balanced)
        }
        let clock = clocks[position]
        return .step(clock == fastest ? .turbo : (clock == slowest ? .silent : .balanced))
    }

    private func refreshFanContext(apply: Bool) {
        setFanContext(fanContext(), apply: apply)
    }

    private func setFanContext(_ context: FanModeController.Context, apply: Bool) {
        let failure = fanModes.setContext(context, apply: apply)
        if fanProfileAvailable != fanModes.isAvailable { fanProfileAvailable = fanModes.isAvailable }
        if fanProfileTitle != fanModes.title { fanProfileTitle = fanModes.title }
        if fanProfileLocked != fanModes.isLocked { fanProfileLocked = fanModes.isLocked }
        report(fanFailure: failure)
    }

    private func report(fanFailure: String?) {
        guard let failure = fanFailure else { return }
        alert = Alert(title: NSLocalizedString("The Fan Profile Was Not Applied", comment: "Alert title when a fan profile could not be applied"),
                      message: failure)
    }

    /// 0.7.6 (FR-A3): Tell the user when the driver refused a change instead of silently
    /// snapping the control back.
    private func reportRefusal(_ result: kern_return_t) {
        guard result != KERN_SUCCESS else { return }
        let message: String
        if let helper = lastHelperMessage {
            lastHelperMessage = nil
            message = helper
        } else if result == kIOReturnNotPrivileged {
            message = NSLocalizedString("""
            Changing this setting needs administrator rights.

            Approve the request in the driver's dialog ('Once' or 'Until Process Terminate'), run AMD Power Gadget as root, or boot with '-amdpnopchk'.
            """, comment: "Alert message shown when a power setting change is refused for lack of privilege")
        } else {
            message = String(format: NSLocalizedString("The driver returned error 0x%08X.", comment: "Alert message with the driver's error code"), UInt32(bitPattern: result))
        }
        alert = Alert(title: NSLocalizedString("The Change Was Not Applied", comment: "Alert title shown when the driver refuses a power setting change"),
                      message: message)
    }

    // MARK: - System information

    private func buildSystemInfo() {
        let id = processor.cpuidBasic
        // 0.7.6 (FR-A2): No force-unwraps on the system configuration.
        let config = processor.systemConfig
        let unknown = NSLocalizedString("Unknown", comment: "Placeholder shown when a system value is not available")
        func cpuid(_ i: Int) -> UInt64 { id.indices.contains(i) ? id[i] : 0 }
        let supported = cpuid(7) == 1
            ? NSLocalizedString("Yes", comment: "CPU support status: supported")
            : NSLocalizedString("Not yet :)", comment: "CPU support status: not yet supported")
        let memGB = (Int(config["mem"] ?? "") ?? 0) / 1024
        var storage = "?"
        if let rs = config["rs"], let rsMB = Int(rs) { storage = "\(rsMB / 1024)" }

        processorName = config["cpu"] ?? unknown
        boardValid = processor.boardValid
        let board = processor.boardVendor.isEmpty || processor.boardVendor == unknown
            ? processor.boardName
            : "\(processor.boardName) (\(processor.boardVendor))"
        systemInfo = [
            InfoRow(id: "family", label: NSLocalizedString("Family / Model", comment: "System info row"),
                    value: String(format: "%02Xh / %02Xh", UInt32(truncatingIfNeeded: cpuid(0)), UInt32(truncatingIfNeeded: cpuid(1)))),
            InfoRow(id: "cores", label: NSLocalizedString("Cores", comment: "System info row"),
                    value: String(format: NSLocalizedString("%d physical, %d logical", comment: "System info: core counts"), Int(cpuid(2)), Int(cpuid(3)))),
            InfoRow(id: "cache", label: NSLocalizedString("Cache", comment: "System info row"),
                    value: String(format: NSLocalizedString("L1 %d KB, L2 %d MB, L3 %d MB", comment: "System info: cache sizes (L1 and L2 total, L3 shared)"),
                                  Int(cpuid(4) &* cpuid(2)), Int(cpuid(5) &* cpuid(2) / 1024), Int(cpuid(6) / 1024))),
            InfoRow(id: "board", label: NSLocalizedString("Motherboard", comment: "System info row"), value: board),
            InfoRow(id: "gpu", label: NSLocalizedString("Graphics", comment: "System info row"), value: config["gpu"] ?? unknown),
            InfoRow(id: "memory", label: NSLocalizedString("Memory", comment: "System info row"),
                    value: String(format: NSLocalizedString("%d GB, storage %@ GB", comment: "System info: memory and storage size"), memGB, storage)),
            InfoRow(id: "os", label: NSLocalizedString("macOS", comment: "System info row"), value: config["os"] ?? unknown),
            InfoRow(id: "driver", label: NSLocalizedString("Driver", comment: "System info row: AMDRyzenCPUPowerManagement version"),
                    value: processor.AMDRyzenCPUPowerManagementVersion),
            InfoRow(id: "supported", label: NSLocalizedString("CPU Supported", comment: "System info row"), value: supported)
        ]
    }

    // MARK: - Formatting

    static func suffixNumber(_ value: UInt64) -> String {
        let number = Double(value)
        guard number >= 1000 else { return "\(value)" }
        let exponent = min(Int(log10(number) / 3), 6)
        let units = ["K", "M", "G", "T", "P", "E"]
        let rounded = (10 * number / pow(1000, Double(exponent))).rounded() / 10
        return "\(rounded)\(units[exponent - 1])"
    }
}
