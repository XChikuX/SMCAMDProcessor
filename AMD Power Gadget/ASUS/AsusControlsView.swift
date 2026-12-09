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

    var alert: Alert?
    private var timer: Timer?

    init() {
        asus.refresh()
        if let first = asus.curveFans.first { selectedFan = first }
        if asus.hasChargeLimit { showChargeLimit(asus.readChargeLimit()) }
        if asus.hasFanCurve { loadCurves(for: selectedFan) }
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
    }

    // MARK: - Charge limit

    private func showChargeLimit(_ value: UInt8?) {
        if let value, AsusSMC.allowedChargeLimits.contains(value) {
            chargeLimit = value
            chargeStatus = String(format: NSLocalizedString("Limit AsusSMC has set since boot: %d %%.", comment: "Charge limit status"), Int(value))
        } else {
            chargeLimit = nil
            chargeStatus = value == nil
                ? NSLocalizedString("The charge limit could not be read.", comment: "Charge limit status")
                : NSLocalizedString("Not changed since boot: the firmware keeps the last limit it was given.", comment: "Charge limit status")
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
            loadError = NSLocalizedString("The firmware curves could not be read.", comment: "Fan curve error")
        }
    }

    private func showCurveStatus() {
        curveStatus = lastWritten == nil
            ? NSLocalizedString("No custom curve was written since boot: the fan follows the firmware curve of the active mode.", comment: "Fan curve status")
            : NSLocalizedString("A custom curve was written since boot (Load: Last Written shows it). It stays active until the fan mode changes.", comment: "Fan curve status")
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
            report(.failed(NSLocalizedString("The curve was sent, but AsusSMC does not report it as the last written curve.", comment: "Fan curve error after a write that did not stick")))
            return
        }
        if case .ok = outcome {
            curveStatus = String(format: NSLocalizedString("Custom %@ curve sent to the EC. It stays active until the fan mode changes.", comment: "Fan curve status after a successful write"), fan.name)
        }
        report(outcome)
    }

    private func report(_ outcome: AsusSMC.Outcome) {
        if case .failed(let message) = outcome {
            alert = Alert(title: NSLocalizedString("The Change Was Not Applied", comment: "Alert title shown when an ASUS setting change fails"),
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
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .pastelWindowBackground()
        .tint(Pastel.accent)
        .frame(minWidth: 600, minHeight: 420)
        .navigationTitle(NSLocalizedString("ASUS Controls", comment: "Title of the ASUS charge limit and fan curve window"))
        .navigationSubtitle(model.asus.description)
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
                Text(NSLocalizedString("The charge-limit key (ASCL) is not available. It needs AsusSMC with the wmifix2 patch or newer, and firmware that exposes the battery charge-limit device.", comment: "Shown when the ASUS charge limit is not available"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(NSLocalizedString("Battery Charge Limit", comment: "ASUS window section title"))
        } footer: {
            if model.asus.hasChargeLimit {
                Text(NSLocalizedString("The firmware cannot report the limit it holds. The selection shows the last limit AsusSMC set since boot (AsusSMC 1.4.4 and newer count the boot argument and the battery toggle too; older versions only count this window); with none, the firmware keeps the last limit it was given (for example from Windows). The boot argument asussmccharge=60, 80 or 100 (no leading dash) sets it at every boot.", comment: "Explanation of the ASUS charge limit"))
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
                     ? NSLocalizedString("AsusSMC did not find the firmware fan-curve interface at boot, so no fan-curve keys are registered.", comment: "Shown when AsusSMC has fan-curve support but the firmware probe failed")
                     : String(format: NSLocalizedString("Fan-curve control needs AsusSMC 1.4.3 (wmifix3) or newer. Loaded: %@.", comment: "Shown when the loaded AsusSMC has no fan-curve keys"), model.asus.description))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(NSLocalizedString("Fan Curve", comment: "ASUS window section title"))
        } footer: {
            if model.asus.hasFanCurve {
                Text(NSLocalizedString("Fan duty is percent of full speed, not rpm. A custom curve replaces the firmware curve until the fan mode changes (Fn+F5 or Armoury Crate): the EC then goes back to that mode's own curve, so apply the custom curve again after a mode change. The Balanced, Silent and Turbo curves are the firmware's and are never changed. AsusSMC refuses a curve that decreases, or whose hottest point is above 100 °C or runs the fan under 60 %.", comment: "Explanation of the ASUS fan curve"))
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
                Text(NSLocalizedString("Fan speeds are not available.", comment: "ASUS live reading: no fan keys"))
                    .foregroundStyle(.secondary)
            }
            if let temperature = model.cpuTemperature {
                LabeledContent {
                    Text(String(format: NSLocalizedString("%.0f °C", comment: "ASUS live reading: temperature value"), temperature)).monospacedDigit()
                } label: {
                    Label(NSLocalizedString("CPU Temperature", comment: "ASUS live reading label"), systemImage: "thermometer.medium")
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
            Text(NSLocalizedString("Changes go to the laptop's embedded controller through the AMD Power Gadget helper, which asks for an administrator password once when it is set up.", comment: "ASUS window explanation of how changes are written"))
        }
    }
}
