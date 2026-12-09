//
//  PowerToolViewController.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 3/3/20.
//

import Cocoa

class PowerToolViewController: NSViewController, NSWindowDelegate {

    @IBOutlet weak var cpuFreqGraph: CPUPowerStepView!
    
    var timer : Timer?
    
    var validStatesClock : [Float] = []
    var validStateIndexes : [Int] = []
    
    @IBOutlet weak var basicLabel: NSTextField!
    @IBOutlet weak var overviewSpeedShift: CPUSpeedShiftView!
    
    @IBOutlet weak var configTabView: NSTabView!
    @IBOutlet weak var configControl: NSSegmentedControl!
    @IBAction func onConfigControl(_ sender: Any) {
        configTabView.selectTabViewItem(at: configControl.indexOfSelectedItem)
    }
    
    @IBOutlet weak var pStateControl: NSSegmentedControl!
    @IBAction func onPStateControl(_ sender: Any) {
        
    }
    
    
    @IBOutlet var vsView: NSVisualEffectView!
    @IBOutlet weak var boxView: NSBox!
    func toggleTranslucency(enabled : Bool) {
        vsView.state = enabled ? .active : .inactive
        boxView.isTransparent = enabled
    }
    
    @IBOutlet weak var boardHelpButton: NSButton!
    @IBAction func boardHelp(_ sender: Any) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("To enable motherboard display:", comment: "Title of the help alert for showing motherboard information")
        alert.informativeText = NSLocalizedString("""
        Open your OpenCore config file,

        Go to Misc -> Security -> ExposeSensitiveData,

        Set the value to 0x08 to expose board information.
        """, comment: "Instructions for exposing motherboard information in OpenCore")
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        presentAlert(alert)
    }
    
    private func presentAlert(_ alert: NSAlert) {
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }
    
    /// 0.7.6 (FR-A3): Tell the user when the driver refused a change instead of silently
    /// snapping the checkbox back.
    private func reportRefusal(_ result: kern_return_t) {
        guard result != KERN_SUCCESS else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("The Change Was Not Applied", comment: "Alert title shown when the driver refuses a power setting change")
        if let message = lastHelperMessage {
            lastHelperMessage = nil
            alert.informativeText = message
        } else if result == kIOReturnNotPrivileged {
            alert.informativeText = NSLocalizedString("""
            Changing this setting needs administrator rights.

            Approve the request in the driver's dialog ('Once' or 'Until Process Terminate'), run AMD Power Gadget as root, or boot with '-amdpnopchk'.
            """, comment: "Alert message shown when a power setting change is refused for lack of privilege")
        } else {
            alert.informativeText = String(format: NSLocalizedString("The driver returned error 0x%08X.", comment: "Alert message with the driver's error code"), UInt32(bitPattern: result))
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        presentAlert(alert)
    }
    /// 0.7.7 (FR-H2): CPU changes go through the root helper (no password after the one-time
    /// setup). When the helper cannot be used the direct driver call is tried, which may ask
    /// for approval in the driver's own dialog.
    private var lastHelperMessage: String?
    private var fanModes: FanModeController?
    /// 0.7.7 (FR-A10): The live graphs (formerly the separate Power Gadget window).
    private var graphs: MetricGraphGrid?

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

    @IBOutlet weak var cpbSupportedBox: NSButton!
    @IBOutlet weak var cpbEnabledBox: NSButton!
    @IBAction func cpbEnabledBox(_ sender: Any) {
        // Core Performance Boost always asks for the administrator password.
        switch PrivilegedCPUWrite.setCPB(enabled: cpbEnabledBox.state == .on) {
        case .ok, .cancelled:
            break
        case .failed(let message):
            lastHelperMessage = message
            reportRefusal(kIOReturnError)
        }
        updateCPB()
        refreshFanContext(apply: true)
    }
    
    @IBOutlet weak var asaBox: NSButton!
    @IBAction func onASA(_ sender: Any) {
        let enabled = asaBox.state == .on
        let result = privileged("PPM", enabled ? 1 : 0, fallback: { ProcessorModel.shared.setPPM(enabled: enabled) })

        if result == KERN_SUCCESS {
            overviewSpeedShift.setOptions(newOptions: nil, selection: enabled ? -1 : 0)
        }

        updateASA()
        if result == KERN_SUCCESS { updatePStateDef(); refreshFanContext(apply: true) }
        reportRefusal(result)
    }
    
    @IBOutlet weak var lpmBox: NSButton!
    @IBAction func onLPM(_ sender: Any) {
        let enabled = lpmBox.state == .on
        let result = privileged("LPM", enabled ? 1 : 0, fallback: { ProcessorModel.shared.setLPM(enabled: enabled) })
        updateLPM()
        reportRefusal(result)
    }
    
    @IBOutlet weak var topLabel1: NSTextField!
    @IBOutlet weak var topLabel2: NSTextField!
    
    var updateTime : Double = 0.25
    var freqMax : Float = 0
    var instDelta : UInt64 = 0
    var sumCount = 0
    
    static var activeSelf : PowerToolViewController?
    static func launch(forceFocus: Bool = false){
        if let vc = PowerToolViewController.activeSelf {
            vc.view.window?.orderFrontRegardless()
        } else {
            let mainStoryboard = NSStoryboard.init(name: NSStoryboard.Name("Main"), bundle: nil)
            let controller = mainStoryboard.instantiateController(withIdentifier: NSStoryboard.SceneIdentifier("AMDPowerTool")) as! NSWindowController
            controller.showWindow(self)

            controller.window?.isMovableByWindowBackground = true
            
            if forceFocus {controller.window?.orderFrontRegardless()}
        }
    }
    
    /// The fan profile the CPU settings call for (see FanModeController).
    private func fanContext(selectedIndex: Int? = nil) -> FanModeController.Context {
        let model = ProcessorModel.shared
        if model.getCPB()[1] { return .boost }
        if model.getPPM() { return .automatic }
        let index = selectedIndex ?? model.getPState()
        let indexes = model.getValidPStateIndexes()
        let clocks = model.getValidPStateClocks()
        guard let position = indexes.firstIndex(of: index), clocks.indices.contains(position),
              let fastest = clocks.max(), let slowest = clocks.min(), fastest != slowest else {
            return .step(.balanced)
        }
        let clock = clocks[position]
        return .step(clock == fastest ? .turbo : (clock == slowest ? .silent : .balanced))
    }

    private func refreshFanContext(apply: Bool) {
        fanModes?.setContext(fanContext(), apply: apply)
    }

    @IBAction func fanControlButton(_ sender: Any) {
        // ASUS laptops: the embedded controller drives the fans; AsusSMC exposes the
        // fan curve, and probing desktop Super I/O chips there is pointless.
        if AsusSMC.shared.isLoaded {
            AsusControlViewController.launch(forceFocus: true)
        } else {
            SystemMonitorViewController.launch()
        }
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        validStatesClock = ProcessorModel.shared.getValidPStateClocks()
        validStateIndexes = ProcessorModel.shared.getValidPStateIndexes()
        cpuFreqGraph.setup(totalCores: ProcessorModel.shared.getNumOfCore())

        sampleCPUGraph()

        timer = Timer.scheduledTimer(withTimeInterval: updateTime, repeats: true, block: { (_) in
            self.sampleCPUGraph()
        })

        setupOverview()

        updatePStateDef()
        updateCPB()
        updateASA()

        fanModes = FanModeController(in: view) { [weak self] in self?.fanControlButton(self as Any) }
        refreshFanContext(apply: false)
        
        topLabel1.font = NSFont(name: "SF Pro Rounded", size: 32)
        topLabel2.font = NSFont(name: "SF Pro Rounded", size: 32)
        
        toggleTranslucency(enabled: UserDefaults.standard.bool(forKey: "usetranslucency"))
        
        PowerToolViewController.activeSelf = self
        AppDelegate.updateDockIcon()
    }
    
    private var widened = false

    /// 0.7.7 (FR-A8): More horizontal room. The window can be resized sideways (it was a fixed
    /// 612 pt wide), opens wider, and the graph and the configuration panel stretch with it.
    /// Controls on the right edge follow the edge. The height stays fixed.
    private func widenWindow() {
        guard !widened, let window = view.window else { return }
        widened = true
        func visit(_ v: NSView) {
            if v is NSBox && v.frame.width >= 500 && v.frame.height >= 150 && v.frame.height < 640 {
                v.autoresizingMask = [.width, .minYMargin]           // the graph box and the configuration box
            } else if v is NSPopUpButton || v is NSSegmentedControl || v is FanWindowButton || v is CPUSpeedShiftView
                        || (v is NSTextField && v.frame.minX > 380 && v.frame.width < 200 && v.frame.maxY > 220 && v.frame.maxY < 280 && v.enclosingScrollView == nil && v.superview?.superview is NSTabView) {
                v.autoresizingMask = [.minXMargin, .minYMargin]      // pinned to the right edge
            }
            for sub in v.subviews { visit(sub) }
        }
        visit(view)
        if let outer = view.subviews.first(where: { $0 is NSBox }) { outer.autoresizingMask = [.width, .height] }
        embedGraphs()

        window.styleMask.insert(.resizable)
        let height = window.contentRect(forFrameRect: window.frame).height
        // Controls (610) + graphs (2 x 220 + 12) + margins and the box border.
        let minimum: CGFloat = graphs == nil ? 612 : 610 + 452 + 20 + 2
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.width ?? 1440
        let width = max(minimum, min(graphs == nil ? 860 : 1300, available - 40))
        window.contentMinSize = NSSize(width: minimum, height: height)
        window.contentMaxSize = NSSize(width: 2400, height: height)
        window.setContentSize(NSSize(width: width, height: height))
        if graphs != nil { window.center() }
    }

    /// 0.7.7 (FR-A10): One window instead of two. The graphs of the old Power Gadget window
    /// (plus a fan graph) sit to the right of the controls, inside the same box, and the two
    /// share the extra width.
    private func embedGraphs() {
        guard graphs == nil, let content = boxView.contentView,
              content.subviews.count == 1, let controls = content.subviews.first else { return }
        let grid = MetricGraphGrid(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)
        controls.translatesAutoresizingMaskIntoConstraints = false
        let evenSplit = controls.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.5)
        evenSplit.priority = .defaultLow
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            controls.topAnchor.constraint(equalTo: content.topAnchor),
            controls.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            controls.widthAnchor.constraint(greaterThanOrEqualToConstant: 610),
            evenSplit,
            grid.leadingAnchor.constraint(equalTo: controls.trailingAnchor),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        graphs = grid
        grid.sample(metric: ProcessorModel.shared.getMetric(forced: true))
    }

    override func viewWillAppear() {
        view.window?.delegate = self
        // Lay the window out before it shows, so it does not open narrow and then jump.
        widenWindow()
        if timer == nil || !timer!.isValid{
            timer = Timer.scheduledTimer(withTimeInterval: updateTime, repeats: true, block: { (_) in
                self.sampleCPUGraph()
            })
        }
    }
    
    override func viewWillDisappear() {
        timer?.invalidate()
    }
    

    
    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        PowerToolViewController.activeSelf = nil
        AppDelegate.updateDockIcon()
    }
    
    func sampleCPUGraph() {
        let metric = ProcessorModel.shared.getMetric(forced: true)
        let load = ProcessorModel.shared.getLoadIndex()
        let a = ProcessorModel.shared.getInstructionDelta()
        // 0.7.6 (FR-A2): metric[3...] and freqs.max()! crashed on a short or empty reply.
        let freqs = ProcessorModel.shared.coreFrequencies(from: metric)
        
        // An empty state list (all P-states disabled, or the table has not
        // been read yet) would make the graph force-unwrap an empty array.
        if !validStatesClock.isEmpty && !freqs.isEmpty {
            cpuFreqGraph.setFreqData(data: freqs,
                                     states: validStatesClock, load: load)
        }

        freqMax = max(freqMax, freqs.max() ?? 0)
        instDelta = instDelta &+ a.reduce(0, &+)

        if sumCount >= Int(1 / updateTime) {
            
            topLabel1.stringValue = String(format: NSLocalizedString("%.1f GHz", comment: "Maximum core frequency shown in the power tool"), freqMax * 0.001)
            topLabel2.stringValue = suffixNumber(number: NSNumber(value: instDelta))
            graphs?.sample(metric: metric)

            sumCount = 0
            freqMax = 0
            instDelta = 0
            // 0.7.6 (FR-A5): Re-read the P-state table once per second, not on every
            // 250 ms tick (two driver calls per tick for a table that rarely changes).
            updatePStateDef()
        } else {
            sumCount += 1
        }
    }
    
    @IBAction func onOverviewSpeedStep(_ sender: Any) {
        let selected = overviewSpeedShift.selectedItem
        guard validStateIndexes.indices.contains(selected) else { return }
        let index = validStateIndexes[selected]
        var result = privileged("PPM", 0, fallback: { ProcessorModel.shared.setPPM(enabled: false) })
        // 0.7.7: The firmware ships the 2640 MHz step disabled; choosing it enables it first.
        if result == KERN_SUCCESS && !ProcessorModel.shared.isPStateEnabled(index) {
            result = privileged("ENABLEPSTATE", index, fallback: {
                var definitions = ProcessorModel.shared.getPStateDef()
                guard definitions.indices.contains(index) else { return kIOReturnBadArgument }
                definitions[index] |= 0x8000000000000000
                let written = ProcessorModel.shared.setPState(def: definitions)
                return written == 0 ? KERN_SUCCESS : kern_return_t(truncatingIfNeeded: written)
            })
        }
        if result == KERN_SUCCESS {
            result = privileged("PSTATE", index, fallback: { ProcessorModel.shared.setPState(state: index) })
        }
        updateASA()
        updatePStateDef()
        if result == KERN_SUCCESS {
            // The metric that carries the current state is read on the next tick.
            fanModes?.setContext(fanContext(selectedIndex: index), apply: true)
        }
        reportRefusal(result)
    }
    
    func setupOverview() {
        let id = ProcessorModel.shared.cpuidBasic
        let supported = id.count > 7 && id[7] == 1 ? NSLocalizedString("Yes", comment: "CPU support status: supported") : NSLocalizedString("Not yet :)", comment: "CPU support status: not yet supported")
        
        // 0.7.6 (FR-A2): No force-unwraps on the system configuration (a machine without a
        // "display" PCI device has no "gpu" entry, which crashed the Power Tool).
        let config = ProcessorModel.shared.systemConfig
        let unknown = NSLocalizedString("Unknown", comment: "Placeholder shown when a system value is not available")
        let memGB = (Int(config["mem"] ?? "") ?? 0) / 1024
        var storageGB = "?"
        if let rs = config["rs"], let rsMB = Int(rs) {
            storageGB = "\(rsMB / 1024)"
        }
         
        basicLabel.stringValue = String(format: NSLocalizedString("""
        %@
        Family: %02Xh, Model: %02Xh
        Physical: %d, Logical: %d
        L1(Total): %d KB, L2(Total): %d MB, L3(Shared): %d MB

        Motherboard: %@
        %@
        Graphics: %@
        Memory: %dGB, Storage: %@GB

        macOS Version: %@
        AMDRyzenCPUPowerManagement:
          Version: %@, CPU Supported: %@
        """, comment: "System information overview shown in the power tool"),
        config["cpu"] ?? unknown,
        UInt32(id[0]), UInt32(id[1]), UInt32(id[2]), UInt32(id[3]), UInt32(id[4] * id[2]), UInt32(id[5] * id[2] / 1024), UInt32(id[6] / 1024),
        ProcessorModel.shared.boardName,
        ProcessorModel.shared.boardVendor,
        config["gpu"] ?? unknown,
        memGB, storageGB,
        config["os"] ?? unknown,
        ProcessorModel.shared.AMDRyzenCPUPowerManagementVersion,
        supported)
        if ProcessorModel.shared.boardValid {
            boardHelpButton.removeFromSuperview()
        }
    }
    
    func updatePStateDef() {
        ProcessorModel.shared.refreshPStateDef()
        validStatesClock = ProcessorModel.shared.getValidPStateClocks()
        validStateIndexes = ProcessorModel.shared.getValidPStateIndexes()
        let pstateCur = ProcessorModel.shared.getPState()
        let s = ProcessorModel.shared.getPPM()
        let pdt = validStatesClock.map{ String(format: NSLocalizedString("%dMHz", comment: "Frequency of a speed step option"), Int($0)) }
        let selection = s ? -1 : (validStateIndexes.firstIndex(of: pstateCur) ?? -1)
        overviewSpeedShift.setOptions(newOptions: pdt, selection: selection)
    }
    
    func updateCPB() {
        let s = ProcessorModel.shared.getCPB()
        
        cpbSupportedBox.state = s[0] ? NSControl.StateValue.on : NSControl.StateValue.off
        cpbEnabledBox.state = s[1] ? NSControl.StateValue.on : NSControl.StateValue.off
    }
    
    func updateASA() {
        let s = ProcessorModel.shared.getPPM()
        
        asaBox.state = s ? NSControl.StateValue.on : NSControl.StateValue.off
        updateLPM()
    }
    
    func updateLPM() {
        lpmBox.isEnabled = ProcessorModel.shared.getPPM()
        
        let s = ProcessorModel.shared.getLPM()
        
        lpmBox.state = s ? NSControl.StateValue.on : NSControl.StateValue.off
    }
    
    @IBAction func openGitHub(_ sender: Any) {
        NSWorkspace.shared.open(URL(string: "https://github.com/trulyspinach/SMCAMDProcessor")!)
    }
    
    func suffixNumber(number:NSNumber) -> String {
        var num:Double = number.doubleValue
        let sign = ((num < 0) ? "-" : "" )

        num = fabs(num)
        if (num < 1000.0){
            return "\(sign)\(num)"
        }
        let exp:Int = Int(log10(num) / 3.0 )
        let units:[String] = ["K","M","G","T","P","E"]
        let roundedNum:Double = round(10 * num / pow(1000.0,Double(exp))) / 10

        return "\(sign)\(roundedNum)\(units[exp-1])"
    }
}
