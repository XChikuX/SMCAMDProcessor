//
//  AsusControlsView.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A12): The ASUS Controls window in SwiftUI (FR-AS3, FR-AS6): live fan speeds
//  (F0Ac/F1Ac), the battery charge limit (ASCL) and the custom fan curves of the CPU fan
//  (FC0R/FC1R/FC2R/FCST) and the GPU fan (FG0R/FG1R/FG2R/FGST). The reads, writes and checks
//  are the AppKit version's, unchanged; each part still appears only when its SMC keys exist.
//  The window is content (a grouped form), so it uses standard controls and no custom glass.
//
//  0.7.7 (FR-AS10): A GPU Mode section for AsusSMC 1.4.6/1.4.7: three buttons in the manner
//  of Armoury Crate (icons drawn here). Ultimate and Hybrid show the MUX (read only; there is
//  no MUX write, see AsusSMC.swift), Eco is the dGPU power switch (GPUC/GPUS). Hidden until the
//  MUX is known. "Off" asks for confirmation; the kext's own guards decide whether it runs.
//

import Charts
import SwiftUI

@Observable
final class AsusControlsModel {

    struct Alert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    let asus = AsusSMC.shared

    // Live readings (polled once per second while the window is open)
    private(set) var cpuTemperature: Double?
    private(set) var fanSpeeds: [(AsusFan, Int)] = []

    // Charge limit
    private(set) var chargeLimit: UInt8?
    private(set) var chargeStatus = ""

    // Fan curve
    private(set) var selectedFan: AsusFan = .cpu
    /// Firmware curves of the selected fan, indexed by AsusFanMode.
    private(set) var modeCurves: [AsusFanCurve?] = [nil, nil, nil]
    private(set) var lastWritten: AsusFanCurve?
    /// Editor text, one entry per point.
    var temperatureText = Array(repeating: "", count: AsusFanCurve.pointCount)
    var dutyText = Array(repeating: "", count: AsusFanCurve.pointCount)
    private(set) var curveStatus = ""
    private(set) var loadError: String?

    // Graphics (FR-AS10)
    private(set) var gpuStatus: AsusGpuStatus?
    /// GPUS's sequence when this window sent a request; its outcome is reported once it ends.
    private var gpuRequestSequence: UInt8?
    /// The MUX as read at boot (GMUX), used until GPUS has read it.
    private(set) var bootMux: AsusGpuStatus.Mux?

    var alert: Alert?
    private var timer: Timer?

    init() {
        asus.refresh()
        if let first = asus.curveFans.first { selectedFan = first }
        if asus.hasChargeLimit { showChargeLimit(asus.readChargeLimit()) }
        if asus.hasFanCurve { loadCurves(for: selectedFan) }
        bootMux = asus.readMuxKey()
        updateLive()
    }

    func startSampling() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateLive() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopSampling() {
        timer?.invalidate()
        timer = nil
    }

    private func updateLive() {
        let readings = asus.readLiveReadings()
        // 0.7.7 (FR-A12): Written only when changed, so only the live rows redraw.
        if cpuTemperature != readings.cpuTemperature { cpuTemperature = readings.cpuTemperature }
        let speeds = AsusFan.allCases.compactMap { fan in readings.fanSpeeds[fan].map { (fan, $0) } }
        if !speeds.elementsEqual(fanSpeeds, by: { $0.0 == $1.0 && $0.1 == $1.1 }) { fanSpeeds = speeds }
        // GPUS never calls the firmware, so it can be polled with the rest.
        let gpu = asus.readGpuStatus()
        if gpu != gpuStatus { gpuStatus = gpu }
        if let sent = gpuRequestSequence, let gpu, !gpu.isBusy, gpu.sequence != sent {
            gpuRequestSequence = nil
            if gpu.result >= 2, let text = gpu.resultText {
                alert = Alert(title: NSLocalizedString("GPU Mode Not Changed", comment: "Alert title when a dGPU switch fails"), message: text)
            }
        }
    }

    // MARK: - Graphics

    /// The MUX from GPUS once it has been read, else from the boot-time GMUX key.
    var mux: AsusGpuStatus.Mux? {
        if let status = gpuStatus, status.mux != .notRead { return status.mux }
        return bootMux ?? gpuStatus?.mux
    }

    /// The mode to show, nil to hide the section: the MUX was not read and the dGPU is on.
    var gpuMode: GpuMode? {
        let mode = GpuMode(status: gpuStatus, mux: mux)
        return mode == .unknown ? nil : mode
    }

    func requestGpu(_ request: AsusGpuStatus.Request) {
        let sequence = gpuStatus?.sequence
        let outcome = asus.requestGpu(request)
        if case .ok = outcome { gpuRequestSequence = sequence }
        report(outcome)
        updateLive()
    }

    // MARK: - Charge limit

    private func showChargeLimit(_ value: UInt8?) {
        if let value, AsusSMC.allowedChargeLimits.contains(value) {
            chargeLimit = value
            chargeStatus = String(format: NSLocalizedString("Boot limit: %d %%.", comment: "Charge limit status"), Int(value))
        } else {
            chargeLimit = nil
            chargeStatus = value == nil
                ? NSLocalizedString("Charge limit unavailable.", comment: "Charge limit status")
                : NSLocalizedString("Unchanged since boot.", comment: "Charge limit status")
        }
    }

    func setChargeLimit(_ percent: UInt8) {
        guard AsusSMC.allowedChargeLimits.contains(percent) else { return }
        let outcome = asus.setChargeLimit(percent)
        showChargeLimit(asus.readChargeLimit())
        if case .ok = outcome {
            chargeStatus = String(format: NSLocalizedString("Charge limit set to %d %%.", comment: "Charge limit status after a successful change"), Int(percent))
        }
        report(outcome)
    }

    // MARK: - Fan curve

    func selectFan(_ fan: AsusFan) {
        guard fan != selectedFan, asus.curveFans.contains(fan) else { return }
        selectedFan = fan
        loadCurves(for: fan)
    }

    /// Reads the selected fan's firmware curves (three WMI calls) and its last written curve,
    /// and starts the editor from the last written curve, else from Balanced.
    private func loadCurves(for fan: AsusFan) {
        modeCurves = AsusFanMode.allCases.map { asus.readModeCurve(fan, $0) }
        lastWritten = asus.readLastWrittenCurve(fan)
        showCurveStatus()
        if let start = lastWritten ?? modeCurves[AsusFanMode.balanced.rawValue] ?? modeCurves.compactMap({ $0 }).first {
            setEditor(start)
            loadError = nil
        } else {
            loadError = NSLocalizedString("Fan curves unavailable.", comment: "Fan curve error")
        }
    }

    private func showCurveStatus() {
        curveStatus = lastWritten == nil
            ? NSLocalizedString("Using the firmware curve.", comment: "Fan curve status")
            : NSLocalizedString("Custom curve active until the fan mode changes.", comment: "Fan curve status")
    }

    private func setEditor(_ curve: AsusFanCurve) {
        temperatureText = curve.temperatures.map { "\($0)" }
        dutyText = curve.duties.map { "\($0)" }
    }

    /// The curve in the editor, nil while a field is empty or out of range.
    var editorCurve: AsusFanCurve? {
        var temperatures: [UInt8] = []
        var duties: [UInt8] = []
        for i in 0..<AsusFanCurve.pointCount {
            guard temperatureText.indices.contains(i), dutyText.indices.contains(i),
                  let t = Int(temperatureText[i].trimmingCharacters(in: .whitespaces)), (0...100).contains(t),
                  let d = Int(dutyText[i].trimmingCharacters(in: .whitespaces)), (0...100).contains(d) else { return nil }
            temperatures.append(UInt8(t))
            duties.append(UInt8(d))
        }
        return AsusFanCurve(temperatures: temperatures, duties: duties)
    }

    /// Why the editor's curve cannot be applied, or nil when it can.
    var editorError: String? {
        if let loadError { return loadError }
        guard let curve = editorCurve else {
            return NSLocalizedString("Every point needs a temperature (0-100 °C) and a fan duty (0-100 %).", comment: "Fan curve validation error")
        }
        return curve.validationError
    }

    func loadMode(_ mode: AsusFanMode) {
        // Re-read: these keys query the firmware on every read.
        if let curve = asus.readModeCurve(selectedFan, mode) {
            modeCurves[mode.rawValue] = curve
            setEditor(curve)
            loadError = nil
        } else {
            alert = Alert(title: NSLocalizedString("The Curve Could Not Be Loaded", comment: "Alert title when a firmware fan curve cannot be read"),
                          message: String(format: NSLocalizedString("The %@ curve could not be read.", comment: "Fan curve error"), mode.name))
        }
    }

    func loadLastWritten() {
        lastWritten = asus.readLastWrittenCurve(selectedFan)
        if let curve = lastWritten { setEditor(curve) }
    }

    func applyCurve() {
        guard let curve = editorCurve, curve.validationError == nil else { return }
        let fan = selectedFan
        let outcome = asus.setFanCurve(curve, for: fan)
        lastWritten = asus.readLastWrittenCurve(fan)
        if case .ok = outcome, lastWritten != curve {
            report(.failed(NSLocalizedString("The curve was sent but not confirmed.", comment: "Fan curve error after a write that did not stick")))
            return
        }
        if case .ok = outcome {
            curveStatus = String(format: NSLocalizedString("Custom %@ curve applied until the fan mode changes.", comment: "Fan curve status after a successful write"), fan.name)
        }
        report(outcome)
    }

    private func report(_ outcome: AsusSMC.Outcome) {
        if case .failed(let message) = outcome {
            alert = Alert(title: NSLocalizedString("Change Failed", comment: "Alert title shown when an ASUS setting change fails"),
                          message: message)
        }
    }

    static func modeColor(_ mode: AsusFanMode) -> Color {
        switch mode {
        case .balanced: return Pastel.sky
        case .silent: return Pastel.mint
        case .turbo: return Pastel.peach
        }
    }
}

// MARK: - View

struct AsusControlsView: View {
    @Bindable var model: AsusControlsModel

    var body: some View {
        Form {
            AsusLiveSection(model: model)
            chargeSection
            curveSection
            if model.gpuMode != nil {
                AsusGraphicsSection(model: model)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .pastelWindowBackground()
        .tint(Pastel.accent)
        .frame(minWidth: 600, minHeight: 420)
        .navigationTitle(NSLocalizedString("ASUS Controls", comment: "Title of the ASUS charge limit and fan curve window"))
        .navigationSubtitle(model.asus.hasGpuSwitch || model.asus.hasMuxKey
                            ? NSLocalizedString("Fan, battery and graphics controls", comment: "ASUS window subtitle")
                            : NSLocalizedString("Fan and battery controls", comment: "ASUS window subtitle"))
        .alert(model.alert?.title ?? "",
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button(NSLocalizedString("Done", comment: "Button title to close the alert"), role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }

    // MARK: Charge limit

    private var chargeSection: some View {
        Section {
            if model.asus.hasChargeLimit {
                Picker(NSLocalizedString("Charge Limit", comment: "ASUS charge limit picker"),
                       selection: Binding<UInt8?>(get: { model.chargeLimit }, set: { if let value = $0 { model.setChargeLimit(value) } })) {
                    ForEach(AsusSMC.allowedChargeLimits, id: \.self) { percent in
                        Text("\(percent) %").tag(Optional(percent))
                    }
                }
                .pickerStyle(.segmented)
                Text(model.chargeStatus)
                    .foregroundStyle(.secondary)
            } else {
                Text(NSLocalizedString("Charge limit is unavailable.", comment: "Shown when the ASUS charge limit is not available"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(NSLocalizedString("Battery Charge Limit", comment: "ASUS window section title"))
        } footer: {
            if model.asus.hasChargeLimit {
                Text(NSLocalizedString("The firmware does not report its current limit. The value shown is the last one set by this app or at boot.", comment: "Explanation of the ASUS charge limit"))
            }
        }
    }

    // MARK: Fan curve

    @ViewBuilder
    private var curveSection: some View {
        Section {
            if model.asus.hasFanCurve {
                if model.asus.curveFans.count > 1 {
                    Picker(NSLocalizedString("Fan", comment: "ASUS fan picker"),
                           selection: Binding(get: { model.selectedFan }, set: { model.selectFan($0) })) {
                        ForEach(model.asus.curveFans, id: \.self) { fan in Text(fan.name).tag(fan) }
                    }
                    .pickerStyle(.segmented)
                } else if let fan = model.asus.curveFans.first {
                    LabeledContent(NSLocalizedString("Fan", comment: "ASUS fan picker"), value: fan.name)
                }
                FanCurveChart(references: AsusFanMode.allCases.compactMap { mode in
                                  model.modeCurves[mode.rawValue].map { (mode.name, AsusControlsModel.modeColor(mode), $0) }
                              },
                              edited: model.editorCurve,
                              editedIsValid: model.editorError == nil)
                    .frame(height: 230)
                curveEditor
                if let error = model.editorError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                }
                HStack {
                    Menu(NSLocalizedString("Load", comment: "Menu loading a fan curve into the editor")) {
                        ForEach(AsusFanMode.allCases, id: \.self) { mode in
                            Button(mode.name) { model.loadMode(mode) }
                                .help(String(format: NSLocalizedString("Load the firmware's %@ curve into the editor.", comment: "Tooltip of a button loading a firmware fan curve"), mode.name))
                        }
                        Divider()
                        Button(NSLocalizedString("Last Written", comment: "Button loading the last written fan curve into the editor")) { model.loadLastWritten() }
                            .disabled(model.lastWritten == nil)
                    }
                    .fixedSize()
                    Spacer()
                    Button(NSLocalizedString("Apply", comment: "Button writing the edited fan curve")) { model.applyCurve() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.editorError != nil)
                }
                Text(model.curveStatus)
                    .foregroundStyle(.secondary)
            } else {
                let isFanCurveBuild = (model.asus.patchLevel ?? 0) >= 3
                Text(isFanCurveBuild
                     ? NSLocalizedString("Fan-curve controls are unavailable on this system.", comment: "Shown when AsusSMC has fan-curve support but the firmware probe failed")
                     : NSLocalizedString("Fan-curve controls are unavailable.", comment: "Shown when the loaded AsusSMC has no fan-curve keys"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(NSLocalizedString("Fan Curve", comment: "ASUS window section title"))
        } footer: {
            if model.asus.hasFanCurve {
                Text(NSLocalizedString("Fan output is a percentage. Custom curves reset when the fan mode changes. Curves must rise and stay at or below 100 °C.", comment: "Explanation of the ASUS fan curve"))
            }
        }
    }

    private var curveEditor: some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("")
                ForEach(0..<AsusFanCurve.pointCount, id: \.self) { i in
                    Text("\(i + 1)").font(.caption).foregroundStyle(.secondary).gridColumnAlignment(.center)
                }
            }
            GridRow {
                Text(NSLocalizedString("Temp (°C)", comment: "Fan curve editor row label")).gridColumnAlignment(.leading)
                ForEach(0..<AsusFanCurve.pointCount, id: \.self) { i in
                    TextField("", text: $model.temperatureText[i])
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 46)
                        .accessibilityLabel(String(format: NSLocalizedString("Point %d temperature", comment: "Accessibility label of a fan curve temperature field"), i + 1))
                }
            }
            GridRow {
                Text(NSLocalizedString("Fan (%)", comment: "Fan curve editor row label")).gridColumnAlignment(.leading)
                ForEach(0..<AsusFanCurve.pointCount, id: \.self) { i in
                    TextField("", text: $model.dutyText[i])
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 46)
                        .accessibilityLabel(String(format: NSLocalizedString("Point %d fan duty", comment: "Accessibility label of a fan curve duty field"), i + 1))
                }
            }
        }
        .labelsHidden()
    }
}

/// The firmware curves of the three fan modes and the curve being edited.
struct FanCurveChart: View {
    let references: [(String, Color, AsusFanCurve)]
    let edited: AsusFanCurve?
    let editedIsValid: Bool

    private var editedName: String { NSLocalizedString("Edited", comment: "Fan curve legend: the curve being edited") }
    private var editedColor: Color { editedIsValid ? .primary : .red }

    private var temperatureDomain: ClosedRange<Double> {
        let temps = (references.flatMap { $0.2.temperatures } + (edited?.temperatures ?? [])).map { Double($0) }
        guard let lo = temps.min(), let hi = temps.max() else { return 30...100 }
        let low = max(0, ((lo - 5) / 10).rounded(.down) * 10)
        let high = max(low + 20, ((hi + 5) / 10).rounded(.up) * 10)
        return low...high
    }

    var body: some View {
        Chart {
            ForEach(references, id: \.0) { name, _, curve in
                ForEach(0..<min(curve.temperatures.count, curve.duties.count), id: \.self) { i in
                    LineMark(x: .value("°C", Double(curve.temperatures[i])),
                             y: .value("%", Double(min(curve.duties[i], 100))),
                             series: .value("Curve", name))
                        .foregroundStyle(by: .value("Curve", name))
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
            }
            if let edited, edited.temperatures.count == AsusFanCurve.pointCount {
                ForEach(0..<AsusFanCurve.pointCount, id: \.self) { i in
                    LineMark(x: .value("°C", Double(edited.temperatures[i])),
                             y: .value("%", Double(min(edited.duties[i], 100))),
                             series: .value("Curve", editedName))
                        .foregroundStyle(by: .value("Curve", editedName))
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                        .symbol(.circle)
                }
            }
        }
        .chartForegroundStyleScale(domain: references.map(\.0) + [editedName],
                                   range: references.map(\.1) + [editedColor])
        .chartXScale(domain: temperatureDomain)
        .chartYScale(domain: 0...100)
        .chartXAxis {
            AxisMarks(values: .stride(by: 10)) { value in
                AxisGridLine()
                AxisValueLabel { if let t = value.as(Double.self) { Text("\(Int(t))°") } }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .stride(by: 20)) { value in
                AxisGridLine()
                AxisValueLabel { if let d = value.as(Double.self) { Text("\(Int(d))%") } }
            }
        }
        .chartLegend(position: .top, alignment: .leading)
    }
}

/// 0.7.7 (FR-A12): The live readings in their own view: the 1 s update redraws these rows
/// only, not the charge-limit controls or the fan-curve chart.
private struct AsusLiveSection: View {
    let model: AsusControlsModel

    var body: some View {
        Section {
            if model.cpuTemperature == nil && model.fanSpeeds.isEmpty {
                Text(NSLocalizedString("No fan data.", comment: "ASUS live reading: no fan keys"))
                    .foregroundStyle(.secondary)
            }
            if let temperature = model.cpuTemperature {
                LabeledContent {
                    Text(String(format: NSLocalizedString("%.0f °C", comment: "ASUS live reading: temperature value"), temperature)).monospacedDigit()
                } label: {
                    Label(NSLocalizedString("CPU Temp", comment: "ASUS live reading label"), systemImage: "thermometer.medium")
                }
            }
            ForEach(model.fanSpeeds, id: \.0) { fan, rpm in
                LabeledContent {
                    Text(String(format: NSLocalizedString("%d rpm", comment: "ASUS live reading: fan speed value"), rpm)).monospacedDigit()
                } label: {
                    Label(fan.name, systemImage: "fan")
                }
            }
        } header: {
            Text(NSLocalizedString("Live", comment: "ASUS window section title"))
        } footer: {
            Text(NSLocalizedString("Changes use the laptop controller. Admin access is requested once.", comment: "ASUS window explanation of how changes are written"))
        }
    }
}

/// 0.7.7 (FR-AS10): The GPU mode as three buttons, in their own view so the 1 s status poll
/// redraws only these. Shown only once the MUX is known (or the dGPU is off).
private struct AsusGraphicsSection: View {
    let model: AsusControlsModel
    @State private var confirmsOff = false

    var body: some View {
        if let mode = model.gpuMode {
            let status = model.gpuStatus
            Section(NSLocalizedString("GPU Mode", comment: "ASUS window section title")) {
                GpuModeTiles(mode: mode,
                             canSwitchOff: status?.canSwitchOff ?? false,
                             canSwitchOn: status?.canSwitchOn ?? false,
                             isBusy: status?.isBusy ?? false,
                             switchOff: { confirmsOff = true },
                             switchOn: { model.requestGpu(.on) })
            }
            .alert(NSLocalizedString("Switch the dGPU Off?", comment: "Confirmation title for switching the dGPU off"),
                   isPresented: $confirmsOff) {
                Button(NSLocalizedString("Cancel", comment: "Button cancelling the dGPU switch-off"), role: .cancel) {}
                Button(NSLocalizedString("Switch Off", comment: "Button confirming the dGPU switch-off"), role: .destructive) { model.requestGpu(.off) }
            } message: {
                Text(NSLocalizedString("It stays off after a restart. Disable NootRX first, or macOS may not start.", comment: "Confirmation message for switching the dGPU off"))
            }
        }
    }
}

// MARK: - GPU mode tiles

/// The three GPU modes this firmware has, named as in Armoury Crate.
enum GpuMode: Equatable {
    case ultimate, hybrid, eco, unknown

    init(status: AsusGpuStatus?, mux: AsusGpuStatus.Mux?) {
        if status?.isFirmwareOff == true { self = .eco; return }
        switch mux {
        case .discrete?: self = .ultimate
        case .hybrid?: self = .hybrid
        default: self = .unknown
        }
    }
}

/// Three big buttons in the manner of Armoury Crate's GPU mode switch: a colour badge with an
/// SF Symbol per mode (no ASUS artwork). Ultimate only shows the state (the MUX is set in
/// Windows), Hybrid switches the dGPU back on from Eco, and Eco switches it off. The highlight
/// springs to the active mode, its symbol bounces, and a button dips while pressed (all off
/// with Reduce Motion).
struct GpuModeTiles: View {
    let mode: GpuMode
    let canSwitchOff: Bool
    let canSwitchOn: Bool
    let isBusy: Bool
    let switchOff: () -> Void
    let switchOn: () -> Void

    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            GpuModeButton(style: .ultimate, isActive: mode == .ultimate, isEnabled: false, isBusy: false,
                          highlight: highlight, action: {})
            GpuModeButton(style: .hybrid, isActive: mode == .hybrid, isEnabled: mode == .eco && canSwitchOn,
                          isBusy: isBusy && mode == .eco, highlight: highlight, action: switchOn)
            GpuModeButton(style: .eco, isActive: mode == .eco, isEnabled: canSwitchOff,
                          isBusy: isBusy && mode != .eco, highlight: highlight, action: switchOff)
        }
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.74), value: mode)
    }
}

/// How each mode looks: its name, symbol and badge colours. The badge colours are fixed (like
/// an app icon) so the white symbol reads in light and dark mode.
private enum GpuModeStyle {
    case ultimate, hybrid, eco

    var title: String {
        switch self {
        case .ultimate: return NSLocalizedString("Ultimate", comment: "GPU mode")
        case .hybrid: return NSLocalizedString("Hybrid", comment: "GPU mode")
        case .eco: return NSLocalizedString("Eco", comment: "GPU mode")
        }
    }

    var symbol: String {
        switch self {
        case .ultimate: return "gauge.with.dots.needle.100percent"
        case .hybrid: return "gauge.with.dots.needle.50percent"
        case .eco: return "leaf.fill"
        }
    }

    /// Light (top leading) to deep (bottom trailing).
    var colors: (Color, Color) {
        switch self {
        case .ultimate: return (Color(hex: 0xFF9A5C), Color(hex: 0xE5486E))
        case .hybrid: return (Color(hex: 0x62B4F5), Color(hex: 0x3A6BD6))
        case .eco: return (Color(hex: 0x5DD39E), Color(hex: 0x1C9A74))
        }
    }
}

private struct GpuModeButton: View {
    let style: GpuModeStyle
    let isActive: Bool
    let isEnabled: Bool
    let isBusy: Bool
    let highlight: Namespace.ID
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounce = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let (light, deep) = style.colors
        Button(action: action) {
            VStack(spacing: 10) {
                badge(light: light, deep: deep)
                Text(style.title)
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background {
                ZStack {
                    shape.fill(Pastel.grid.opacity(0.05))
                    shape.strokeBorder(Pastel.grid.opacity(0.16), lineWidth: 1)
                    if isActive {
                        // One highlight that moves between the buttons.
                        ZStack {
                            shape.fill(LinearGradient(colors: [light.opacity(0.16), deep.opacity(0.10)],
                                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                            shape.strokeBorder(LinearGradient(colors: [light, deep], startPoint: .topLeading, endPoint: .bottomTrailing),
                                               lineWidth: 1.5)
                        }
                        .matchedGeometryEffect(id: "highlight", in: highlight)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isBusy { ProgressView().controlSize(.small).padding(9) }
            }
            .contentShape(shape)
        }
        .buttonStyle(GpuTileButtonStyle(reduceMotion: reduceMotion))
        .allowsHitTesting(isEnabled)
        .opacity(isEnabled || isActive ? 1 : 0.6)
        .onChange(of: isActive) { _, active in if active { bounce += 1 } }
        .accessibilityLabel(style.title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func badge(light: Color, deep: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return ZStack {
            if isActive {
                shape.fill(LinearGradient(colors: [light, deep], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: deep.opacity(0.45), radius: 9, y: 4)
                // A soft sheen across the top, as on an app icon.
                shape.fill(LinearGradient(colors: [.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center))
                shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
            } else {
                shape.fill(Pastel.grid.opacity(0.10))
                shape.strokeBorder(Pastel.grid.opacity(0.14), lineWidth: 0.75)
            }
            Image(systemName: style.symbol)
                .font(.system(size: 26, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(isActive ? Color.white : Color.secondary)
                .symbolEffect(.bounce.up, value: reduceMotion ? 0 : bounce)
        }
        .frame(width: 58, height: 58)
    }
}

/// The press feedback: the button dips and brightens while held, and springs back.
private struct GpuTileButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .brightness(configuration.isPressed ? 0.06 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}
