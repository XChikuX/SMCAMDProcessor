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
        if result == kIOReturnNotPrivileged {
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
    @IBOutlet weak var cpbSupportedBox: NSButton!
    @IBOutlet weak var cpbEnabledBox: NSButton!
    @IBAction func cpbEnabledBox(_ sender: Any) {
        let result = ProcessorModel.shared.setCPB(enabled: cpbEnabledBox.state == .on)
        updateCPB()
        reportRefusal(result)
    }
    
    @IBOutlet weak var asaBox: NSButton!
    @IBAction func onASA(_ sender: Any) {
        let result = ProcessorModel.shared.setPPM(enabled: asaBox.state == .on)

        if result == KERN_SUCCESS {
            overviewSpeedShift.setOptions(newOptions: nil, selection: asaBox.state == .on ? -1 : 0)
        }

        updateASA()
        reportRefusal(result)
    }
    
    @IBOutlet weak var lpmBox: NSButton!
    @IBAction func onLPM(_ sender: Any) {
        let result = ProcessorModel.shared.setLPM(enabled: lpmBox.state == .on)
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
        
        topLabel1.font = NSFont(name: "SF Pro Rounded", size: 32)
        topLabel2.font = NSFont(name: "SF Pro Rounded", size: 32)
        
        toggleTranslucency(enabled: UserDefaults.standard.bool(forKey: "usetranslucency"))
        
        PowerToolViewController.activeSelf = self
        AppDelegate.updateDockIcon()
    }
    
    override func viewWillAppear() {
        view.window?.delegate = self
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
        var result = ProcessorModel.shared.setPPM(enabled: false)
        if result == KERN_SUCCESS {
            result = ProcessorModel.shared.setPState(state: validStateIndexes[selected])
        }
        updateASA()
        updatePStateDef()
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
