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
//  0.7.7 (FR-AS10): A GPU Mode section for AsusSMC 1.4.6/1.4.7, as tiles in the manner of
//  Armoury Crate (icons drawn here): Ultimate and Hybrid show the MUX (read only; there is no
//  MUX write, see AsusSMC.swift), Eco is the dGPU power switch (GPUC/GPUS). "Off" asks for
//  confirmation; the kext's own guards decide whether it runs.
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
    }

    // MARK: - Graphics

    /// The MUX from GPUS once it has been read, else from the boot-time GMUX key.
    var mux: AsusGpuStatus.Mux? {
        if let status = gpuStatus, status.mux != .notRead { return status.mux }
        return bootMux ?? gpuStatus?.mux
    }

    func requestGpu(_ request: AsusGpuStatus.Request) {
        report(asus.requestGpu(request))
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
            if model.asus.hasGpuSwitch || model.asus.hasMuxKey {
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

/// 0.7.7 (FR-AS10): The GPU MUX and the dGPU power switch, in their own view so the 1 s status
/// poll redraws only these rows.
private struct AsusGraphicsSection: View {
    let model: AsusControlsModel
    @State private var confirmsOff = false

    var body: some View {
        Section {
            if let status = model.gpuStatus {
                GpuModeTiles(mode: GpuMode(status: status, mux: model.mux),
                             canSwitchOff: status.canSwitchOff,
                             canSwitchOn: status.canSwitchOn,
                             offRefusal: Self.offRefusal(status, mux: model.mux),
                             switchOff: { confirmsOff = true },
                             switchOn: { model.requestGpu(.on) })
                if !status.isFirmwareOff && status.isBranchPresent {
                    LabeledContent(NSLocalizedString("Graphics Driver", comment: "ASUS graphics row label"),
                                   value: status.isDriverAttached ? NSLocalizedString("In use", comment: "dGPU driver state")
                                                                  : NSLocalizedString("None", comment: "dGPU driver state"))
                }
                HStack(spacing: 8) {
                    if status.isBusy {
                        ProgressView().controlSize(.small)
                        Text(status.stageText).foregroundStyle(.secondary)
                    } else if let result = status.resultText {
                        Text(result).foregroundStyle(.secondary)
                    } else if model.mux == .notRead {
                        Text(NSLocalizedString("The MUX has not been read since boot.", comment: "ASUS graphics hint")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(NSLocalizedString("Check", comment: "Button running the dGPU switch-off checks")) { model.requestGpu(.check) }
                        .disabled(status.isBusy)
                        .help(NSLocalizedString("Read the MUX and check whether the dGPU can be switched off, without switching.", comment: "Tooltip of the dGPU check button"))
                }
            } else {
                // AsusSMC 1.4.6 with asussmcgmux=1: the boot-time MUX read only.
                GpuModeTiles(mode: GpuMode(status: nil, mux: model.mux), canSwitchOff: false, canSwitchOn: false,
                             offRefusal: NSLocalizedString("Needs AsusSMC 1.4.7.", comment: "Why the dGPU cannot be switched off"),
                             switchOff: {}, switchOn: {})
            }
        } header: {
            Text(NSLocalizedString("GPU Mode", comment: "ASUS window section title"))
        } footer: {
            Text(NSLocalizedString("Ultimate and Hybrid are set in Windows (Armoury Crate); macOS needs Ultimate, because the integrated GPU has no macOS driver. Eco switches the dGPU off and needs Hybrid with no graphics driver on the dGPU.", comment: "Explanation of the ASUS GPU mode section"))
        }
        .alert(NSLocalizedString("Switch the Discrete GPU Off?", comment: "Confirmation title for switching the dGPU off"),
               isPresented: $confirmsOff) {
            Button(NSLocalizedString("Cancel", comment: "Button cancelling the dGPU switch-off"), role: .cancel) {}
            Button(NSLocalizedString("Switch Off", comment: "Button confirming the dGPU switch-off"), role: .destructive) { model.requestGpu(.off) }
        } message: {
            Text(NSLocalizedString("It stays off after a restart until you switch it on again. Before restarting, disable NootRX in config.plist or switch the dGPU back on: NootRX may stop macOS from starting without the GPU. This switch has not been tested on hardware yet.", comment: "Confirmation message for switching the dGPU off"))
        }
    }

    /// Why Eco is not offered, for its tooltip; nil when it is.
    private static func offRefusal(_ status: AsusGpuStatus, mux: AsusGpuStatus.Mux?) -> String? {
        if status.canSwitchOff { return nil }
        if status.isBusy { return NSLocalizedString("A request is running.", comment: "Why the dGPU cannot be switched off") }
        if status.isFirmwareOff { return NSLocalizedString("The dGPU is already off.", comment: "Why the dGPU cannot be switched off") }
        if mux == .discrete { return NSLocalizedString("The panel is on the dGPU (Ultimate). Switch to Hybrid in Windows first.", comment: "Why the dGPU cannot be switched off") }
        if status.isDriverAttached { return NSLocalizedString("A graphics driver is using the dGPU.", comment: "Why the dGPU cannot be switched off") }
        return NSLocalizedString("The GPU's ACPI node was not found.", comment: "Why the dGPU cannot be switched off")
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

/// Large selectable tiles in the manner of Armoury Crate's GPU mode switch, with icons drawn
/// here (no artwork is copied). Ultimate only shows the state: the MUX is set in Windows. Hybrid
/// switches the dGPU back on from Eco, and Eco switches it off.
struct GpuModeTiles: View {
    let mode: GpuMode
    let canSwitchOff: Bool
    let canSwitchOn: Bool
    let offRefusal: String?
    let switchOff: () -> Void
    let switchOn: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            GpuModeTile(title: NSLocalizedString("Ultimate", comment: "GPU mode"),
                        subtitle: NSLocalizedString("Panel on the dGPU", comment: "GPU mode detail"),
                        isActive: mode == .ultimate, isEnabled: false,
                        help: NSLocalizedString("Set in Windows (Armoury Crate).", comment: "GPU mode tooltip"),
                        action: {}) { GpuGlyph.ultimate }
            GpuModeTile(title: NSLocalizedString("Hybrid", comment: "GPU mode"),
                        subtitle: NSLocalizedString("Panel on the iGPU", comment: "GPU mode detail"),
                        isActive: mode == .hybrid, isEnabled: mode == .eco && canSwitchOn,
                        help: mode == .eco ? NSLocalizedString("Switch the dGPU back on.", comment: "GPU mode tooltip")
                                           : NSLocalizedString("Set in Windows (Armoury Crate).", comment: "GPU mode tooltip"),
                        action: switchOn) { GpuGlyph.hybrid }
            GpuModeTile(title: NSLocalizedString("Eco", comment: "GPU mode"),
                        subtitle: NSLocalizedString("dGPU off", comment: "GPU mode detail"),
                        isActive: mode == .eco, isEnabled: canSwitchOff,
                        help: offRefusal ?? NSLocalizedString("Switch the dGPU off.", comment: "GPU mode tooltip"),
                        action: switchOff) { GpuGlyph.eco }
        }
        .padding(.vertical, 4)
    }
}

private struct GpuModeTile<Icon: View>: View {
    let title: String
    let subtitle: String
    let isActive: Bool
    let isEnabled: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder let icon: Icon
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            VStack(spacing: 8) {
                icon
                    .frame(width: 56, height: 44)
                    .foregroundStyle(isActive ? Pastel.accent : Color.secondary)
                VStack(spacing: 2) {
                    Text(title).font(.headline)
                        .foregroundStyle(isActive ? Pastel.accent : Color.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background {
                shape.fill(isActive ? AnyShapeStyle(Pastel.accent.opacity(0.14))
                                    : AnyShapeStyle(Pastel.grid.opacity(hovering && isEnabled ? 0.10 : 0.05)))
            }
            .overlay {
                shape.strokeBorder(isActive ? Pastel.accent : Pastel.grid.opacity(0.18), lineWidth: isActive ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Pastel.accent)
                        .padding(7)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        // The active tile stays bright even though it cannot be pressed again.
        .allowsHitTesting(isEnabled)
        .opacity(isEnabled || isActive ? 1 : 0.55)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(title + ", " + subtitle)
        .accessibilityHint(help)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// The tile icons: a display, the discrete GPU card, the integrated GPU chip and a leaf, drawn
/// as vector shapes on a 56 x 44 grid so they scale and take the tile's colour.
private enum GpuGlyph {
    private static let line = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
    private static let idle = StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: [3, 2.5])

    private static func grid<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack { content() }.frame(width: 56, height: 44)
    }

    /// The panel wired straight to the discrete GPU.
    static var ultimate: some View {
        grid {
            DisplayShape().stroke(style: line).frame(width: 30, height: 23).position(x: 15, y: 11.5)
            WireShape(points: [CGPoint(x: 31, y: 8), CGPoint(x: 45, y: 8), CGPoint(x: 45, y: 25)]).stroke(style: line)
            GpuCardShape().fill(.tint.opacity(0.22)).frame(width: 24, height: 17).position(x: 44, y: 34)
            GpuCardShape().stroke(style: line).frame(width: 24, height: 17).position(x: 44, y: 34)
        }
    }

    /// The panel on the integrated chip, the discrete card idle beside it.
    static var hybrid: some View {
        grid {
            DisplayShape().stroke(style: line).frame(width: 30, height: 23).position(x: 15, y: 11.5)
            WireShape(points: [CGPoint(x: 15, y: 23), CGPoint(x: 15, y: 29)]).stroke(style: line)
            ChipShape().fill(.tint.opacity(0.22)).frame(width: 14, height: 14).position(x: 15, y: 36)
            ChipShape().stroke(style: line).frame(width: 14, height: 14).position(x: 15, y: 36)
            GpuCardShape().stroke(style: idle).frame(width: 24, height: 17).position(x: 44, y: 34).opacity(0.75)
        }
    }

    /// The discrete card switched off, with a leaf.
    static var eco: some View {
        grid {
            GpuCardShape().stroke(style: idle).frame(width: 32, height: 22).position(x: 18, y: 31).opacity(0.75)
            LeafShape().fill(.tint.opacity(0.22)).frame(width: 20, height: 24).position(x: 44, y: 13)
            LeafShape().stroke(style: line).frame(width: 20, height: 24).position(x: 44, y: 13)
        }
    }
}

/// A monitor: rounded screen, neck and foot.
private struct DisplayShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let screen = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.74)
        p.addRoundedRect(in: screen, cornerSize: CGSize(width: 3, height: 3), style: .continuous)
        p.move(to: CGPoint(x: r.midX, y: screen.maxY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY - 1))
        p.move(to: CGPoint(x: r.midX - r.width * 0.22, y: r.maxY - 1)); p.addLine(to: CGPoint(x: r.midX + r.width * 0.22, y: r.maxY - 1))
        return p
    }
}

/// A graphics card: board with a fan and the bracket edge.
private struct GpuCardShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let board = CGRect(x: r.minX + r.width * 0.12, y: r.minY, width: r.width * 0.88, height: r.height * 0.82)
        p.addRoundedRect(in: board, cornerSize: CGSize(width: 2.5, height: 2.5), style: .continuous)
        let fan = min(board.height * 0.62, board.width * 0.4)
        p.addEllipse(in: CGRect(x: board.midX - fan / 2 + board.width * 0.08, y: board.midY - fan / 2, width: fan, height: fan))
        p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.move(to: CGPoint(x: board.minX + 3, y: board.maxY)); p.addLine(to: CGPoint(x: board.minX + 3, y: r.maxY))
        p.addLine(to: CGPoint(x: board.minX + board.width * 0.45, y: r.maxY))
        return p
    }
}

/// An integrated GPU: a square die with pins on each side.
private struct ChipShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let inset = r.width * 0.2
        let die = r.insetBy(dx: inset, dy: inset)
        p.addRoundedRect(in: die, cornerSize: CGSize(width: 1.5, height: 1.5))
        for i in 1...2 {
            let f = CGFloat(i) / 3
            let x = die.minX + die.width * f, y = die.minY + die.height * f
            p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: die.minY))
            p.move(to: CGPoint(x: x, y: die.maxY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
            p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: die.minX, y: y))
            p.move(to: CGPoint(x: die.maxX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        return p
    }
}

/// A leaf with its midrib.
private struct LeafShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let tip = CGPoint(x: r.maxX, y: r.minY), base = CGPoint(x: r.minX + r.width * 0.12, y: r.maxY - r.height * 0.1)
        p.move(to: base)
        p.addQuadCurve(to: tip, control: CGPoint(x: r.minX - r.width * 0.05, y: r.minY + r.height * 0.05))
        p.addQuadCurve(to: base, control: CGPoint(x: r.maxX + r.width * 0.05, y: r.maxY - r.height * 0.15))
        p.closeSubpath()
        p.move(to: base); p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.move(to: base); p.addQuadCurve(to: CGPoint(x: r.maxX - r.width * 0.18, y: r.minY + r.height * 0.2),
                                         control: CGPoint(x: r.midX, y: r.midY + r.height * 0.05))
        return p
    }
}

/// A wire through points given in the 56 x 44 icon grid.
private struct WireShape: Shape {
    let points: [CGPoint]

    func path(in r: CGRect) -> Path {
        var p = Path()
        let sx = r.width / 56, sy = r.height / 44
        for (i, point) in points.enumerated() {
            let q = CGPoint(x: r.minX + point.x * sx, y: r.minY + point.y * sy)
            if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        return p
    }
}
