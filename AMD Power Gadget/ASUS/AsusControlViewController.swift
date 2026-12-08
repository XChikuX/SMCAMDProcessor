//
//  AsusControlViewController.swift
//  AMD Power Gadget
//
//  0.7.6 (FR-AS3): "ASUS Controls" window for ASUS laptops running AsusSMC: live fan speeds
//  (F0Ac/F1Ac), the battery charge limit (ASCL) and the custom fan curves of the CPU fan
//  (FC0R/FC1R/FC2R/FCST) and the GPU fan (FG0R/FG1R/FG2R/FGST). Built in code so the
//  storyboard stays untouched. Each part only appears when its SMC keys exist.
//

import Cocoa

/// Plots the firmware curves of the three fan modes and the curve being edited.
final class AsusFanCurveView: NSView {
    struct Reference {
        let name: String
        let color: NSColor
        let curve: AsusFanCurve
    }

    var references: [Reference] = [] { didSet { needsDisplay = true } }
    var edited: AsusFanCurve? { didSet { needsDisplay = true } }
    var editedIsValid = true { didSet { needsDisplay = true } }

    private let margin = NSEdgeInsets(top: 26, left: 44, bottom: 30, right: 14)

    private var temperatureRange: (Double, Double) {
        let temps = (references.flatMap { $0.curve.temperatures } + (edited?.temperatures ?? [])).map { Double($0) }
        guard let lo = temps.min(), let hi = temps.max() else { return (30, 100) }
        let low = max(0, floor((lo - 5) / 10) * 10)
        let high = max(low + 20, ceil((hi + 5) / 10) * 10)
        return (low, high)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()

        let plot = NSRect(x: margin.left, y: margin.bottom,
                          width: bounds.width - margin.left - margin.right,
                          height: bounds.height - margin.top - margin.bottom)
        guard plot.width > 20, plot.height > 20 else { return }
        let (tLow, tHigh) = temperatureRange

        func point(_ temperature: UInt8, _ duty: UInt8) -> NSPoint {
            let x = plot.minX + CGFloat((Double(temperature) - tLow) / (tHigh - tLow)) * plot.width
            let y = plot.minY + CGFloat(min(Double(duty), 100) / 100) * plot.height
            return NSPoint(x: x, y: y)
        }

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: NSColor.secondaryLabelColor
        ]

        // Grid: every 10 C and every 20 %.
        NSColor.separatorColor.setStroke()
        var t = tLow
        while t <= tHigh + 0.1 {
            let x = plot.minX + CGFloat((t - tLow) / (tHigh - tLow)) * plot.width
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: plot.minY))
            line.line(to: NSPoint(x: x, y: plot.maxY))
            line.lineWidth = 0.5
            line.stroke()
            let label = NSAttributedString(string: "\(Int(t))°", attributes: labelAttributes)
            label.draw(at: NSPoint(x: x - label.size().width / 2, y: plot.minY - 16))
            t += 10
        }
        for duty in stride(from: 0, through: 100, by: 20) {
            let y = plot.minY + CGFloat(duty) / 100 * plot.height
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: y))
            line.line(to: NSPoint(x: plot.maxX, y: y))
            line.lineWidth = 0.5
            line.stroke()
            let label = NSAttributedString(string: "\(duty)%", attributes: labelAttributes)
            label.draw(at: NSPoint(x: plot.minX - label.size().width - 6, y: y - label.size().height / 2))
        }

        func stroke(_ curve: AsusFanCurve, color: NSColor, width: CGFloat, markers: Bool) {
            guard curve.temperatures.count == AsusFanCurve.pointCount else { return }
            let path = NSBezierPath()
            for i in 0..<AsusFanCurve.pointCount {
                let p = point(curve.temperatures[i], curve.duties[i])
                if i == 0 { path.move(to: p) } else { path.line(to: p) }
            }
            color.setStroke()
            path.lineWidth = width
            path.lineJoinStyle = .round
            path.stroke()
            if markers {
                color.setFill()
                for i in 0..<AsusFanCurve.pointCount {
                    let p = point(curve.temperatures[i], curve.duties[i])
                    NSBezierPath(ovalIn: NSRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)).fill()
                }
            }
        }

        for reference in references {
            stroke(reference.curve, color: reference.color.withAlphaComponent(0.65), width: 1.5, markers: false)
        }
        if let edited = edited {
            stroke(edited, color: editedIsValid ? NSColor.labelColor : NSColor.systemRed, width: 2.5, markers: true)
        }

        // Legend along the top.
        var legendX = plot.minX
        var entries = references.map { ($0.name, $0.color) }
        if edited != nil {
            entries.append((NSLocalizedString("Edited", comment: "Fan curve legend: the curve being edited"),
                            editedIsValid ? NSColor.labelColor : NSColor.systemRed))
        }
        for (name, color) in entries {
            color.setFill()
            NSRect(x: legendX, y: bounds.height - 16, width: 12, height: 3).fill()
            let label = NSAttributedString(string: name, attributes: labelAttributes)
            label.draw(at: NSPoint(x: legendX + 16, y: bounds.height - 21))
            legendX += 16 + label.size().width + 14
        }
    }
}

/// A document view whose origin is its top-left corner, so scrolled content starts at the top.
final class AsusFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Rounded background of a window section. NSBox is not used: it positions its content view
/// with autoresizing, so a box did not grow to fit content laid out with constraints.
final class AsusSectionPanel: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.labelColor.withAlphaComponent(0.04).setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

final class AsusControlViewController: NSViewController, NSWindowDelegate, NSTextFieldDelegate {

    static var activeSelf: AsusControlViewController?
    private static var windowController: NSWindowController?

    static func launch(forceFocus: Bool = false) {
        if let vc = activeSelf, let window = vc.view.window {
            window.makeKeyAndOrderFront(nil)
            if forceFocus { window.orderFrontRegardless() }
            return
        }
        let controller = AsusControlViewController()
        let window = NSWindow(contentViewController: controller)
        window.title = NSLocalizedString("ASUS Controls", comment: "Title of the ASUS charge limit and fan curve window")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false
        window.delegate = controller
        let windowController = NSWindowController(window: window)
        Self.windowController = windowController
        windowController.showWindow(nil)
        window.center()
        if forceFocus {
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
        }
    }

    private let asus = AsusSMC.shared

    // Live readings (polled once per second while the window is open)
    private let liveStatus = AsusControlViewController.label("", secondary: false)
    private var liveTimer: Timer?

    // Charge limit
    private let chargeControl = NSSegmentedControl(labels: AsusSMC.allowedChargeLimits.map { "\($0) %" },
                                                   trackingMode: .selectOne, target: nil, action: nil)
    private let chargeStatus = AsusControlViewController.label("", secondary: true)

    // Fan curve
    private var selectedFan: AsusFan = .cpu
    private let curveView = AsusFanCurveView()
    private var temperatureFields: [NSTextField] = []
    private var dutyFields: [NSTextField] = []
    private let curveStatus = AsusControlViewController.label("", secondary: true)
    private let curveError = AsusControlViewController.label("", secondary: false)
    private let applyButton = NSButton(title: NSLocalizedString("Apply", comment: "Button writing the edited fan curve"), target: nil, action: nil)
    private var loadLastButton: NSButton?
    /// Firmware curves of the selected fan, indexed by AsusFanMode.
    private var modeCurves: [AsusFanCurve?] = [nil, nil, nil]
    private var lastWritten: AsusFanCurve?

    private static func modeColor(_ mode: AsusFanMode) -> NSColor {
        switch mode {
        case .balanced: return .systemBlue
        case .silent: return .systemGreen
        case .turbo: return .systemOrange
        }
    }

    private static func label(_ text: String, secondary: Bool, size: CGFloat = 12, bold: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor
        field.isSelectable = false
        return field
    }

    /// Non-wrapping label (grid cells, headings): it has an intrinsic width.
    private static func plainLabel(_ text: String, secondary: Bool = false, bold: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold ? NSFont.boldSystemFont(ofSize: 12) : NSFont.systemFont(ofSize: 12)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor
        return field
    }

    /// A titled section: bold title above a rounded panel holding the content.
    private static func box(_ title: String, content: NSView) -> NSView {
        let panel = AsusSectionPanel()
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -10)
        ])
        let stack = column([plainLabel(title, bold: true), panel], spacing: 6)
        panel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    /// Vertical stack. Wrapping labels are pinned to the stack's width so their height is
    /// computed for the width they actually get.
    private static func column(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for case let field as NSTextField in views where field.cell?.wraps == true {
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    override func loadView() {
        asus.refresh()

        let title = Self.label(NSLocalizedString("ASUS Controls", comment: "Title of the ASUS charge limit and fan curve window"), secondary: false, size: 17, bold: true)
        let subtitle = Self.label(String(format: NSLocalizedString("%@ is loaded. Changes go to the laptop's embedded controller through the AMD Power Gadget helper, which asks for an administrator password once when it is set up.", comment: "ASUS window subtitle with the detected AsusSMC version"), asus.description), secondary: true)

        var sections: [NSView] = [title, subtitle, liveStatus]
        sections.append(Self.box(NSLocalizedString("Battery Charge Limit", comment: "ASUS window section title"), content: buildChargeSection()))
        sections.append(Self.box(NSLocalizedString("Fan Curve", comment: "ASUS window section title"), content: buildCurveSection()))

        let root = Self.column(sections, spacing: 14)
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        for section in sections {
            section.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -40).isActive = true
        }

        // 0.7.7 (FR-AS6): The content scrolls. It used to be a fixed-size view, so a window
        // taller than the screen could not be scrolled.
        let document = AsusFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            root.topAnchor.constraint(equalTo: document.topAnchor),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalToConstant: 660)
        ])
        documentView = document

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 676, height: 640))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])
        view = scroll
        preferredContentSize = NSSize(width: 676, height: 640)
    }

    private var documentView: NSView?
    private var sizedToContent = false

    /// Fit the window to the content once, but never taller than the screen.
    override func viewDidAppear() {
        super.viewDidAppear()
        guard !sizedToContent, let window = view.window, let document = documentView else { return }
        sizedToContent = true
        document.layoutSubtreeIfNeeded()
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let height = min(document.fittingSize.height, available - 90)
        window.setContentSize(NSSize(width: 676, height: max(360, height)))
        window.center()
    }

    private func buildChargeSection() -> NSView {
        guard asus.hasChargeLimit else {
            return Self.column([Self.label(NSLocalizedString("The charge-limit key (ASCL) is not available. It needs AsusSMC with the wmifix2 patch or newer, and firmware that exposes the battery charge-limit device.", comment: "Shown when the ASUS charge limit is not available"), secondary: true)])
        }
        chargeControl.target = self
        chargeControl.action = #selector(chargeLimitChanged(_:))
        let note = Self.label(NSLocalizedString("The firmware cannot report the limit it holds. The selection shows the last limit AsusSMC set since boot (AsusSMC 1.4.4 and newer count the boot argument and the battery toggle too; older versions only count this window); with none, the firmware keeps the last limit it was given (for example from Windows). The boot argument asussmccharge=60, 80 or 100 (no leading dash) sets it at every boot.", comment: "Explanation of the ASUS charge limit"), secondary: true, size: 11)
        return Self.column([chargeControl, chargeStatus, note])
    }

    private func buildCurveSection() -> NSView {
        guard let firstFan = asus.curveFans.first else {
            let isFanCurveBuild = (asus.patchLevel ?? 0) >= 3
            let text = isFanCurveBuild
                ? NSLocalizedString("AsusSMC did not find the firmware fan-curve interface at boot, so no fan-curve keys are registered.", comment: "Shown when AsusSMC has fan-curve support but the firmware probe failed")
                : String(format: NSLocalizedString("Fan-curve control needs AsusSMC 1.4.3 (wmifix3) or newer. Loaded: %@.", comment: "Shown when the loaded AsusSMC has no fan-curve keys"), asus.description)
            return Self.column([Self.label(text, secondary: true)])
        }
        selectedFan = firstFan

        // A fan picker only when the kext found curves for more than one fan.
        var header: [NSView] = []
        if asus.curveFans.count > 1 {
            let picker = NSSegmentedControl(labels: asus.curveFans.map { $0.name }, trackingMode: .selectOne,
                                            target: self, action: #selector(fanChanged(_:)))
            picker.selectedSegment = 0
            header.append(picker)
        } else {
            header.append(Self.plainLabel(firstFan.name, bold: true))
        }

        curveView.translatesAutoresizingMaskIntoConstraints = false
        curveView.heightAnchor.constraint(equalToConstant: 230).isActive = true

        let formatterFor: (Int) -> NumberFormatter = { maximum in
            let formatter = NumberFormatter()
            formatter.allowsFloats = false
            formatter.minimum = 0
            formatter.maximum = NSNumber(value: maximum)
            return formatter
        }
        var headerRow: [NSView] = [Self.plainLabel("")]
        var tempRow: [NSView] = [Self.plainLabel(NSLocalizedString("Temp (°C)", comment: "Fan curve editor row label"))]
        var dutyRow: [NSView] = [Self.plainLabel(NSLocalizedString("Fan (%)", comment: "Fan curve editor row label"))]
        for i in 0..<AsusFanCurve.pointCount {
            let number = Self.plainLabel("\(i + 1)", secondary: true)
            number.alignment = .center
            headerRow.append(number)
            let temp = NSTextField(string: "")
            temp.formatter = formatterFor(Int(AsusFanCurve.maximumHottestTemperature))
            temp.delegate = self
            temp.alignment = .right
            temp.widthAnchor.constraint(equalToConstant: 50).isActive = true
            temperatureFields.append(temp)
            tempRow.append(temp)
            let duty = NSTextField(string: "")
            duty.formatter = formatterFor(100)
            duty.delegate = self
            duty.alignment = .right
            duty.widthAnchor.constraint(equalToConstant: 50).isActive = true
            dutyFields.append(duty)
            dutyRow.append(duty)
        }
        let grid = NSGridView(views: [headerRow, tempRow, dutyRow])
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        for i in 1...AsusFanCurve.pointCount { grid.column(at: i).xPlacement = .center }
        // Keep the grid at its natural width; the stack view would otherwise stretch it and the
        // extra width lands in one column.
        grid.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        curveError.textColor = .systemRed
        curveError.font = NSFont.systemFont(ofSize: 11)

        var buttons: [NSView] = [Self.plainLabel(NSLocalizedString("Load:", comment: "Label before the buttons that load a fan curve into the editor"))]
        for mode in AsusFanMode.allCases {
            let button = NSButton(title: mode.name, target: self, action: #selector(loadModeCurve(_:)))
            button.toolTip = String(format: NSLocalizedString("Load the firmware's %@ curve into the editor.", comment: "Tooltip of a button loading a firmware fan curve"), mode.name)
            button.tag = mode.rawValue
            buttons.append(button)
        }
        let lastButton = NSButton(title: NSLocalizedString("Last Written", comment: "Button loading the last written fan curve into the editor"),
                                  target: self, action: #selector(loadLastWritten(_:)))
        lastButton.toolTip = NSLocalizedString("Load the last custom curve written since boot into the editor.", comment: "Tooltip of the button loading the last written fan curve")
        loadLastButton = lastButton
        buttons.append(lastButton)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.append(spacer)
        applyButton.target = self
        applyButton.action = #selector(applyCurve(_:))
        applyButton.bezelStyle = .rounded
        applyButton.keyEquivalent = "\r"
        buttons.append(applyButton)
        let buttonRow = NSStackView(views: buttons)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8

        let note = Self.label(NSLocalizedString("Fan duty is percent of full speed, not rpm. A custom curve replaces the firmware curve until the fan mode changes (Fn+F5 or Armoury Crate): the EC then goes back to that mode's own curve, so apply the custom curve again after a mode change. The Balanced, Silent and Turbo curves are the firmware's and are never changed. AsusSMC refuses a curve that decreases, or whose hottest point is above 100 °C or runs the fan under 60 %.", comment: "Explanation of the ASUS fan curve"), secondary: true, size: 11)

        let section = Self.column(header + [curveView, grid, curveError, buttonRow, curveStatus, note])
        curveView.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        buttonRow.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Self.activeSelf = self
        reloadFromSMC()
        updateLiveStatus()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateLiveStatus() }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
        AppDelegate.updateDockIcon()
    }

    func windowWillClose(_ notification: Notification) {
        liveTimer?.invalidate()
        liveTimer = nil
        Self.activeSelf = nil
        Self.windowController = nil
        AppDelegate.updateDockIcon()
    }

    // MARK: - Data

    private func reloadFromSMC() {
        if asus.hasChargeLimit {
            showChargeLimit(asus.readChargeLimit())
        }
        if asus.hasFanCurve {
            loadCurves(for: selectedFan)
        }
    }

    /// Reads the selected fan's firmware curves (three WMI calls) and its last written curve,
    /// and starts the editor from the last written curve, else from Balanced.
    private func loadCurves(for fan: AsusFan) {
        modeCurves = AsusFanMode.allCases.map { asus.readModeCurve(fan, $0) }
        lastWritten = asus.readLastWrittenCurve(fan)
        curveView.references = AsusFanMode.allCases.compactMap { mode in
            modeCurves[mode.rawValue].map { AsusFanCurveView.Reference(name: mode.name, color: Self.modeColor(mode), curve: $0) }
        }
        loadLastButton?.isEnabled = lastWritten != nil
        showCurveStatus()
        if let start = lastWritten ?? modeCurves[AsusFanMode.balanced.rawValue] ?? modeCurves.compactMap({ $0 }).first {
            setEditor(start)
        } else {
            curveView.edited = nil
            curveError.stringValue = NSLocalizedString("The firmware curves could not be read.", comment: "Fan curve error")
            applyButton.isEnabled = false
        }
    }

    private func showCurveStatus() {
        curveStatus.stringValue = lastWritten == nil
            ? NSLocalizedString("No custom curve was written since boot: the fan follows the firmware curve of the active mode.", comment: "Fan curve status")
            : NSLocalizedString("A custom curve was written since boot (Load: Last Written shows it). It stays active until the fan mode changes.", comment: "Fan curve status")
    }

    private func updateLiveStatus() {
        let readings = asus.readLiveReadings()
        var parts: [String] = []
        if let temperature = readings.cpuTemperature {
            parts.append(String(format: NSLocalizedString("CPU %.0f °C", comment: "ASUS live reading: CPU temperature"), temperature))
        }
        for fan in AsusFan.allCases {
            if let rpm = readings.fanSpeeds[fan] {
                parts.append(String(format: NSLocalizedString("%@ %d rpm", comment: "ASUS live reading: fan name and speed"), fan.name, rpm))
            }
        }
        liveStatus.stringValue = parts.isEmpty
            ? NSLocalizedString("Fan speeds are not available.", comment: "ASUS live reading: no fan keys")
            : parts.joined(separator: "   ·   ")
    }

    private func showChargeLimit(_ value: UInt8?) {
        if let value = value, let index = AsusSMC.allowedChargeLimits.firstIndex(of: value) {
            chargeControl.selectedSegment = index
            chargeStatus.stringValue = String(format: NSLocalizedString("Limit AsusSMC has set since boot: %d %%.", comment: "Charge limit status"), Int(value))
        } else {
            chargeControl.selectedSegment = -1
            chargeStatus.stringValue = value == nil
                ? NSLocalizedString("The charge limit could not be read.", comment: "Charge limit status")
                : NSLocalizedString("Not changed since boot: the firmware keeps the last limit it was given.", comment: "Charge limit status")
        }
    }

    private func setEditor(_ curve: AsusFanCurve) {
        for i in 0..<AsusFanCurve.pointCount {
            temperatureFields[i].integerValue = Int(curve.temperatures[i])
            dutyFields[i].integerValue = Int(curve.duties[i])
        }
        editorChanged()
    }

    /// The curve in the editor, nil while a field is empty or out of range.
    private func editorCurve() -> AsusFanCurve? {
        var temperatures: [UInt8] = []
        var duties: [UInt8] = []
        for i in 0..<AsusFanCurve.pointCount {
            guard let t = Int(temperatureFields[i].stringValue.trimmingCharacters(in: .whitespaces)), (0...100).contains(t),
                  let d = Int(dutyFields[i].stringValue.trimmingCharacters(in: .whitespaces)), (0...100).contains(d) else { return nil }
            temperatures.append(UInt8(t))
            duties.append(UInt8(d))
        }
        return AsusFanCurve(temperatures: temperatures, duties: duties)
    }

    private func editorChanged() {
        guard let curve = editorCurve() else {
            curveError.stringValue = NSLocalizedString("Every point needs a temperature (0-100 °C) and a fan duty (0-100 %).", comment: "Fan curve validation error")
            applyButton.isEnabled = false
            curveView.editedIsValid = false
            return
        }
        let error = curve.validationError
        curveError.stringValue = error ?? ""
        applyButton.isEnabled = error == nil
        curveView.edited = curve
        curveView.editedIsValid = error == nil
    }

    func controlTextDidChange(_ obj: Notification) {
        editorChanged()
    }

    // MARK: - Actions

    @objc private func chargeLimitChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard AsusSMC.allowedChargeLimits.indices.contains(index) else { return }
        let percent = AsusSMC.allowedChargeLimits[index]
        let outcome = asus.setChargeLimit(percent)
        showChargeLimit(asus.readChargeLimit())
        report(outcome, success: String(format: NSLocalizedString("Charge limit set to %d %%.", comment: "Charge limit status after a successful change"), Int(percent)), statusLabel: chargeStatus)
    }

    @objc private func fanChanged(_ sender: NSSegmentedControl) {
        guard asus.curveFans.indices.contains(sender.selectedSegment) else { return }
        let fan = asus.curveFans[sender.selectedSegment]
        guard fan != selectedFan else { return }
        selectedFan = fan
        loadCurves(for: fan)
    }

    @objc private func loadModeCurve(_ sender: NSButton) {
        guard let mode = AsusFanMode(rawValue: sender.tag) else { return }
        // Re-read: these keys query the firmware on every read.
        if let curve = asus.readModeCurve(selectedFan, mode) {
            modeCurves[mode.rawValue] = curve
            setEditor(curve)
        } else {
            curveError.stringValue = String(format: NSLocalizedString("The %@ curve could not be read.", comment: "Fan curve error"), mode.name)
        }
    }

    @objc private func loadLastWritten(_ sender: NSButton) {
        lastWritten = asus.readLastWrittenCurve(selectedFan)
        loadLastButton?.isEnabled = lastWritten != nil
        if let curve = lastWritten { setEditor(curve) }
    }

    @objc private func applyCurve(_ sender: NSButton) {
        view.window?.makeFirstResponder(nil)   // commit the field being edited
        guard let curve = editorCurve(), curve.validationError == nil else {
            editorChanged()
            return
        }
        let fan = selectedFan
        let outcome = asus.setFanCurve(curve, for: fan)
        lastWritten = asus.readLastWrittenCurve(fan)
        loadLastButton?.isEnabled = lastWritten != nil
        if case .ok = outcome, lastWritten != curve {
            report(.failed(NSLocalizedString("The curve was sent, but AsusSMC does not report it as the last written curve.", comment: "Fan curve error after a write that did not stick")),
                   success: "", statusLabel: curveStatus)
            return
        }
        report(outcome, success: String(format: NSLocalizedString("Custom %@ curve sent to the EC. It stays active until the fan mode changes.", comment: "Fan curve status after a successful write"), fan.name),
               statusLabel: curveStatus)
    }

    private func report(_ outcome: AsusSMC.Outcome, success: String, statusLabel: NSTextField) {
        switch outcome {
        case .ok:
            statusLabel.stringValue = success
        case .cancelled:
            break
        case .failed(let message):
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("The Change Was Not Applied", comment: "Alert title shown when an ASUS setting change fails")
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
            if let window = view.window {
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else {
                alert.runModal()
            }
        }
    }
}
