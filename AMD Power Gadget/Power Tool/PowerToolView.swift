//
//  PowerToolView.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A12): The main window in SwiftUI for macOS 26 (Tahoe).
//
//  Layout:
//    content    live charts (cores, frequency, temperature, power, fans): plain content, no glass
//    bottom     a floating Liquid Glass speed bar (Auto and the speed steps, plus Core
//               Performance Boost), registered with safeAreaBar so the charts scroll under it
//    inspector  the settings (speed, boost, fan profile, system information): a standard
//               inspector, which Tahoe renders as a glass pane
//    toolbar    system toolbar glass: P-State editor, fan controls, inspector toggle
//
//  Colours: the pastel palette and backdrop from Theme.swift; the toolbar's appearance menu
//  switches between System, Light and Dark.
//
//  Speed: each card is its own view that reads only its own model properties, so the 4 Hz
//  core update redraws the core card alone and the once-a-second history update redraws the
//  history cards; the window itself, the speed bar and the inspector redraw only when their
//  state actually changes.
//
//  Glass follows the liquid-glass skill: only on the control layer, one container for the
//  neighbouring glass surfaces, the glass modifier last, tint only for a live state (boost on,
//  which is also named in the label), no opacity on glass, and the selection animation is off
//  under Reduce Motion. Reduce Transparency and Increase Contrast are left to the system.
//

import SwiftUI

struct PowerToolView: View {
    @Bindable var model: PowerToolModel
    @State private var showsInspector = true
    @State private var showsPStateEditor = false
    @State private var showsBoardHelp = false
    @State private var twoColumns = true

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                CoresCard(model: model)
                // 0.7.7 (FR-A12): A plain grid, not a LazyVGrid: a lazy grid re-measures its
                // rows as the cards update and can move the scroll position. Two columns once
                // there is room for two 320 pt cards.
                Grid(horizontalSpacing: 16, verticalSpacing: 16) {
                    if twoColumns {
                        GridRow {
                            FrequencyCard(model: model)
                            TemperatureCard(model: model)
                        }
                        GridRow {
                            PowerCard(model: model)
                            FanCard(model: model)
                        }
                    } else {
                        FrequencyCard(model: model)
                        TemperatureCard(model: model)
                        PowerCard(model: model)
                        FanCard(model: model)
                    }
                }
                .onGeometryChange(for: Bool.self) { $0.size.width >= 656 } action: { twoColumns = $0 }
            }
            .padding(20)
            .padding(.bottom, 8)
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .pastelWindowBackground()
        .tint(Pastel.accent)
        .safeAreaBar(edge: .bottom) {
            SpeedStepBar(model: model)
                .padding(.bottom, 14)
        }
        .frame(minWidth: 560, minHeight: 520)
        .navigationTitle(NSLocalizedString("AMD Power Gadget", comment: "Main window title"))
        .navigationSubtitle(model.processorName)
        .toolbar { toolbarContent }
        .inspector(isPresented: $showsInspector) {
            PowerInspector(model: model, showsBoardHelp: $showsBoardHelp)
                .inspectorColumnWidth(min: 280, ideal: 320, max: 420)
        }
        .sheet(isPresented: $showsPStateEditor, onDismiss: { model.updatePStates() }) {
            PStateEditorView()
        }
        .alert(model.alert?.title ?? "",
               isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button(NSLocalizedString("Done", comment: "Button title to close the alert"), role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .alert(NSLocalizedString("Show motherboard info", comment: "Title of the help alert for showing motherboard information"),
               isPresented: $showsBoardHelp) {
            Button(NSLocalizedString("Done", comment: "Button title to close the alert"), role: .cancel) {}
        } message: {
            Text(NSLocalizedString("""
            Open your OpenCore config file,

            Set Misc → Security → ExposeSensitiveData to 0x08,

            then save the config.
            """, comment: "Instructions for exposing motherboard information in OpenCore"))
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showsPStateEditor = true
            } label: {
                Label(NSLocalizedString("P-State Editor", comment: "Toolbar button opening the P-State editor"), systemImage: "slider.horizontal.3")
            }
            .help(NSLocalizedString("Edit P-State definitions", comment: "Tooltip of the P-State editor button"))

            Button {
                PowerToolView.openFanControls()
            } label: {
                Label(NSLocalizedString("Fan Controls", comment: "Toolbar button opening the fan control window"), systemImage: "fan")
            }
            .help(NSLocalizedString("Open fan controls", comment: "Tooltip of the button that opens the fan control window"))
        }
        ToolbarSpacer(.fixed)
        ToolbarItem(placement: .primaryAction) {
            AppearanceMenu()
        }
        ToolbarSpacer(.fixed)
        ToolbarItem(placement: .primaryAction) {
            Button {
                showsInspector.toggle()
            } label: {
                Label(NSLocalizedString("Settings", comment: "Toolbar button showing or hiding the settings inspector"), systemImage: "sidebar.trailing")
            }
            .help(NSLocalizedString("Toggle settings", comment: "Tooltip of the inspector toggle"))
        }
    }

    /// ASUS laptops: the embedded controller drives the fans; AsusSMC exposes the fan curve,
    /// and probing desktop Super I/O chips there is pointless (FR-A11).
    static func openFanControls() {
        if AsusSMC.shared.isLoaded {
            AsusControlViewController.launch(forceFocus: true)
        } else {
            SystemMonitorViewController.launch()
        }
    }
}

// MARK: - Cards
//
// One view per card, each reading only its own model properties (FR-A12 speed).

struct CoresCard: View {
    let model: PowerToolModel

    var body: some View {
        MetricCard(title: NSLocalizedString("Cores", comment: "Title of the per-core activity card"),
                   symbol: "cpu",
                   tint: Pastel.peach,
                   detail: String(format: NSLocalizedString("Peak %.1f GHz · %@ inst/s", comment: "Core card summary: highest core frequency in the last second, instructions retired per second"),
                                  model.peakFrequency * 0.001, PowerToolModel.suffixNumber(model.instructionsPerSecond))) {
            CoreActivityView(cores: model.cores, steps: model.steps)
            ChartLegend(items: [(NSLocalizedString("Effective Frequency", comment: "Core chart legend: measured core frequency"), Pastel.sky),
                                (NSLocalizedString("Demand", comment: "Core chart legend: core load on the frequency scale"), Pastel.coral)])
        }
    }
}

struct FrequencyCard: View {
    let model: PowerToolModel

    var body: some View {
        let history = model.frequencyHistory
        MetricCard(title: NSLocalizedString("Frequency", comment: "Title of the frequency graph"),
                   symbol: "speedometer",
                   tint: Pastel.coral,
                   value: model.maxFrequency.map { String(format: NSLocalizedString("%.2f GHz", comment: "Frequency reading"), $0 * 0.001) } ?? "–",
                   detail: model.meanFrequency.map { String(format: NSLocalizedString("Avg %.2f GHz", comment: "Average core frequency"), $0 * 0.001) } ?? "") {
            HistoryChart(series: history, colors: [Pastel.coral, Pastel.apricot],
                         title: NSLocalizedString("Frequency", comment: "Title of the frequency graph"),
                         minimumSpan: 400,
                         format: { String(format: "%.2f", $0 / 1000) })
            ChartLegend(items: [(history[0].name, Pastel.coral), (history[1].name, Pastel.apricot)])
        }
    }
}

struct TemperatureCard: View {
    let model: PowerToolModel

    var body: some View {
        MetricCard(title: NSLocalizedString("Temperature", comment: "Title of the temperature graph"),
                   symbol: "thermometer.medium",
                   tint: Pastel.rose,
                   value: model.temperature.map { String(format: NSLocalizedString("%.1f °C", comment: "Temperature reading"), $0) } ?? "–",
                   detail: model.gpuTemperatures.map { String(format: NSLocalizedString("%@ %.0f °C", comment: "GPU temperature reading: label and value"), $0.label, $0.value) }
                                                .joined(separator: "  ·  ")) {
            // 0.7.7 (FR-A13, FR-A14): CPU, and each GPU whose driver reports a temperature.
            let history = model.temperatureHistory
            let colors = [Pastel.rose, Pastel.sky, Pastel.mint, Pastel.lavender]
            HistoryChart(series: history, colors: colors,
                         title: NSLocalizedString("Temperature", comment: "Title of the temperature graph"),
                         minimumSpan: 6,
                         format: { String(format: "%.0f°", $0) })
            if history.count > 1 {
                ChartLegend(items: zip(history, colors).map { ($0.name, $1) })
            }
        }
    }
}

struct PowerCard: View {
    let model: PowerToolModel

    var body: some View {
        MetricCard(title: NSLocalizedString("Power", comment: "Title of the power graph"),
                   symbol: "bolt",
                   tint: Pastel.lavender,
                   value: model.power.map { String(format: NSLocalizedString("%.1f W", comment: "Power consumption reading"), $0) } ?? "–",
                   detail: model.gpuPowers.map { String(format: NSLocalizedString("%@ %.0f W", comment: "GPU power reading: label and value"), $0.label, $0.value) }
                                          .joined(separator: "  ·  ")) {
            // 0.7.7 (FR-A15): CPU package power, and each GPU whose driver reports its power.
            let history = model.powerHistory
            let colors = [Pastel.lavender, Pastel.sky, Pastel.mint, Pastel.peach]
            HistoryChart(series: history, colors: colors,
                         title: NSLocalizedString("Power", comment: "Title of the power graph"),
                         minimumSpan: 4,
                         format: { String(format: "%.0f W", $0) })
            if history.count > 1 {
                ChartLegend(items: zip(history, colors).map { ($0.name, $1) })
            }
        }
    }
}

struct FanCard: View {
    let model: PowerToolModel

    var body: some View {
        let colors: [Color] = [Pastel.mint, Pastel.sky]
        let history = model.fanHistory
        MetricCard(title: NSLocalizedString("Fans", comment: "Title of the fan speed graph"),
                   symbol: "fan",
                   tint: Pastel.mint,
                   detail: model.fanSummary) {
            HistoryChart(series: history, colors: colors,
                         title: NSLocalizedString("Fans", comment: "Title of the fan speed graph"),
                         minimumSpan: 400)
            if history.count > 1 {
                ChartLegend(items: history.enumerated().map { ($1.name, colors[min($0, colors.count - 1)]) })
            }
        }
    }
}

// MARK: - Appearance

/// System / Light / Dark, applied to the whole app (Theme.swift).
struct AppearanceMenu: View {
    @AppStorage(AppAppearance.defaultsKey) private var stored = AppAppearance.system.rawValue

    var body: some View {
        let current = AppAppearance(rawValue: stored) ?? .system
        Menu {
            Picker(NSLocalizedString("Appearance", comment: "Appearance menu title"), selection: Binding(
                get: { current },
                set: { stored = $0.rawValue; AppAppearance.choose($0) })) {
                ForEach(AppAppearance.allCases) { option in
                    Label(option.title, systemImage: option.symbol).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(NSLocalizedString("Appearance", comment: "Appearance menu title"), systemImage: current.symbol)
        }
        .help(NSLocalizedString("Light, dark, or follow the system", comment: "Tooltip of the appearance menu"))
    }
}

// MARK: - Floating speed bar

/// Auto and the speed steps in one glass capsule, with Core Performance Boost beside it in a
/// second glass capsule. Both share one GlassEffectContainer (glass cannot sample glass);
/// its spacing is below the gap between them, so they render together but do not merge.
struct SpeedStepBar: View {
    let model: PowerToolModel
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectionAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.3) }

    var body: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 12) {
                HStack(spacing: 2) {
                    segment(title: NSLocalizedString("Auto", comment: "Speed bar: Automatic Speed Adjustment"),
                            symbol: "wand.and.sparkles",
                            id: -1,
                            selected: model.automatic,
                            accessibility: NSLocalizedString("Automatic Speed Adjustment", comment: "Accessibility label of the Auto speed button")) {
                        model.setAutomatic(true)
                    }
                    if !model.steps.isEmpty {
                        Divider().frame(height: 16).padding(.horizontal, 4)
                    }
                    ForEach(model.steps) { step in
                        segment(title: String(format: NSLocalizedString("%dMHz", comment: "Frequency of a speed step option"), Int(step.clock)),
                                symbol: nil,
                                id: step.pState,
                                selected: !model.automatic && model.selectedPState == step.pState,
                                accessibility: String(format: NSLocalizedString("Speed step %d MHz", comment: "Accessibility label of a speed step button"), Int(step.clock))) {
                            model.select(step)
                        }
                    }
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)

                if model.cpbSupported {
                    boostButton
                }
            }
        }
        .animation(selectionAnimation, value: model.selectedPState)
        .animation(selectionAnimation, value: model.automatic)
    }

    private func segment(title: String, symbol: String?, id: Int, selected: Bool, accessibility: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol) }
                Text(title).monospacedDigit()
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(selected ? Pastel.onAccent : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
                if selected {
                    Capsule()
                        .fill(Pastel.accent)
                        .matchedGeometryEffect(id: "selection", in: selection)
                }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Gold while boost is on, as in the original app; the label says so too, so the state is not
    /// carried by colour.
    private var boostButton: some View {
        Button {
            model.setBoost(!model.cpbEnabled)
        } label: {
            Label(model.cpbEnabled ? NSLocalizedString("Boost On", comment: "Speed bar: Core Performance Boost is on")
                                   : NSLocalizedString("Boost Off", comment: "Speed bar: Core Performance Boost is off"),
                  systemImage: model.cpbEnabled ? "bolt.fill" : "bolt.slash")
                .font(.callout.weight(.semibold))
                .foregroundStyle(model.cpbEnabled ? Pastel.onGold : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background {
                    if model.cpbEnabled {
                        Capsule().fill(LinearGradient(colors: [Pastel.gold.opacity(0.92), Pastel.gold],
                                                      startPoint: .top, endPoint: .bottom))
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(model.cpbEnabled ? .regular.tint(Pastel.gold.opacity(0.8)).interactive() : .regular.interactive(), in: .capsule)
        .help(NSLocalizedString("Toggle Core Performance Boost. Admin access required.", comment: "Tooltip of the boost button"))
        .accessibilityLabel(NSLocalizedString("Core Performance Boost", comment: "Accessibility label of the boost button"))
        .accessibilityValue(model.cpbEnabled ? NSLocalizedString("On", comment: "Toggle state") : NSLocalizedString("Off", comment: "Toggle state"))
    }
}

// MARK: - Inspector

struct PowerInspector: View {
    let model: PowerToolModel
    @Binding var showsBoardHelp: Bool

    var body: some View {
        Form {
            Section {
                Toggle(NSLocalizedString("Automatic Speed Adjustment", comment: "Setting: PPM"),
                       isOn: Binding(get: { model.automatic }, set: { model.setAutomatic($0) }))
                Toggle(NSLocalizedString("Low Power State", comment: "Setting: LPM"),
                       isOn: Binding(get: { model.lowPower }, set: { model.setLowPower($0) }))
                    .disabled(!model.automatic)
            } header: {
                Text(NSLocalizedString("Speed", comment: "Inspector section"))
            } footer: {
                Text(NSLocalizedString("Choose a fixed step below, or enable Low Power State with Auto.", comment: "Inspector footer for the speed section"))
            }

            Section {
                LabeledContent(NSLocalizedString("Supported", comment: "Setting: CPB supported"),
                               value: model.cpbSupported ? NSLocalizedString("Yes", comment: "CPU support status: supported")
                                                         : NSLocalizedString("No", comment: "Not supported"))
                Toggle(NSLocalizedString("Enabled", comment: "Setting: CPB enabled"),
                       isOn: Binding(get: { model.cpbEnabled }, set: { model.setBoost($0) }))
                    .disabled(!model.cpbSupported)
            } header: {
                Text(NSLocalizedString("Core Performance Boost", comment: "Inspector section"))
            } footer: {
                Text(NSLocalizedString("Each change requires admin access.", comment: "Inspector footer for boost"))
            }

            Section {
                if model.fanProfileAvailable {
                    LabeledContent(NSLocalizedString("Profile", comment: "Setting: fan profile"), value: model.fanProfileTitle)
                    Button(NSLocalizedString("Reapply Profile", comment: "Button re-applying the fan profile")) {
                        model.reapplyFanProfile()
                    }
                    .disabled(model.fanProfileLocked)
                    .tint(Pastel.link)
                }
                Button(NSLocalizedString("Fan Controls…", comment: "Button opening the fan control window")) {
                    PowerToolView.openFanControls()
                }
                .tint(Pastel.link)
            } header: {
                Text(NSLocalizedString("Fans", comment: "Inspector section"))
            } footer: {
                if model.fanProfileAvailable {
                    Text(NSLocalizedString("Fan profile follows CPU speed. Boost uses Turbo; Auto uses the automatic profile.", comment: "Inspector footer for the fan profile"))
                }
            }

            Section(NSLocalizedString("Appearance", comment: "Inspector section")) {
                AppearancePicker()
            }

            Section(NSLocalizedString("System", comment: "Inspector section")) {
                Text(model.processorName)
                    .font(.headline)
                    .textSelection(.enabled)
                ForEach(model.systemInfo) { row in
                    LabeledContent(row.label) {
                        Text(row.value).textSelection(.enabled)
                    }
                }
                if !model.boardValid {
                    Button(NSLocalizedString("Fix Motherboard Display…", comment: "Button explaining how to expose board information")) {
                        showsBoardHelp = true
                    }
                    .tint(Pastel.link)
                }
                Link(NSLocalizedString("Check for Updates", comment: "Link to the project page"),
                     destination: URL(string: "https://github.com/XChikuX/SMCAMDProcessor/releases")!)
                    .tint(Pastel.link)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background { PastelBackground().ignoresSafeArea() }
        .tint(Pastel.accent)
    }
}

/// The appearance choice as a segmented control (inspector).
struct AppearancePicker: View {
    @AppStorage(AppAppearance.defaultsKey) private var stored = AppAppearance.system.rawValue

    var body: some View {
        Picker(NSLocalizedString("Appearance", comment: "Appearance menu title"), selection: Binding(
            get: { AppAppearance(rawValue: stored) ?? .system },
            set: { stored = $0.rawValue; AppAppearance.choose($0) })) {
            ForEach(AppAppearance.allCases) { option in
                Label(option.title, systemImage: option.symbol).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}
