//
//  SystemMonitorViewController.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 5/16/20.
//

import Cocoa

class SystemMonitorViewController: NSViewController, NSTableViewDelegate, NSTableViewDataSource {

    var timer : Timer?
    
    /// 0.7.7 (FR-A10): Set once the Super I/O chip was found, so the main window's fan graph
    /// can read it without starting the probe (which may ask for approval) itself.
    static private(set) var superIOConnected = false

    var numFans = 0
    var fanNames : [String] = []
    var driverLoaded = false
    var fanRpms : [UInt64] = []
    var fanThrottles : [UInt8] = []
    var fanOverridden : [Bool] = []
    
    @IBOutlet weak var tableView: NSTableView!
    
    @IBOutlet weak var chipIntelLabel: NSTextField!
    
    static var activeSelf : SystemMonitorViewController?
    /// 0.7.7 (FR-A12): The open window's controller, set as soon as it is created (activeSelf
    /// waits for viewDidLoad), so a second click brings it forward instead of opening another.
    private static var openController: NSWindowController?
    static func launch(forceFocus: Bool = false) {
        // 0.7.7 (FR-A11): ASUS laptops have no Super I/O fan chip (the probe answers chip ID
        // FF and the table stays empty); their fans are in ASUS Controls.
        if AsusSMC.shared.isLoaded {
            AsusControlViewController.launch(forceFocus: true)
            return
        }
        if let window = openController?.window ?? activeSelf?.view.window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            if forceFocus { window.orderFrontRegardless() }
        } else {
            let mainStoryboard = NSStoryboard.init(name: NSStoryboard.Name("Main"), bundle: nil)
            let controller = mainStoryboard.instantiateController(withIdentifier: NSStoryboard.SceneIdentifier("SystemMonitor")) as! NSWindowController
            openController = controller
            controller.showWindow(self)
            
            if forceFocus {controller.window?.orderFrontRegardless()}
        }
    }
    
    
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        //init smc
        let (initRes, initResult) = ProcessorModel.shared.kernelGetUInt64WithResult(count: 2, selector: 90)
        if initRes[0] != 1{
            
            let alert = NSAlert()
            if initResult == kIOReturnNotPrivileged {
                // 0.7.6 (FR-A3): The one-time chip probe needs approval.
                alert.messageText = NSLocalizedString("Fan Controller Probe Was Not Allowed", comment: "Alert title shown when the Super I/O probe is refused")
                alert.informativeText = NSLocalizedString("Looking for the fan controller chip needs administrator rights. Approve the driver's request, or run AMD Power Gadget as root, then open this window again.", comment: "Alert message shown when the Super I/O probe is refused")
            } else {
                alert.messageText = NSLocalizedString("Could not find a driver for your SMC chip.", comment: "Alert title shown when the SMC chip is not supported")
                alert.informativeText = NSLocalizedString("Your SMC chip is likely not supported yet.", comment: "Alert message shown when the SMC chip is not supported")
            }
            alert.alertStyle = .critical
            alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
            if AsusSMC.shared.isLoaded {
                alert.informativeText += "\n\n" + NSLocalizedString("This ASUS laptop's fans are driven by its embedded controller. Use ASUS Controls for the fan curve and the battery charge limit.", comment: "Hint shown on ASUS laptops when no Super I/O chip is found")
                alert.addButton(withTitle: NSLocalizedString("Open ASUS Controls", comment: "Button title to open the ASUS controls window"))
            } else {
                alert.addButton(withTitle: NSLocalizedString("Report Issue", comment: "Button title to open the issue tracker"))
            }
            let res = alert.runModal()
            
            if res == .alertSecondButtonReturn {
                if AsusSMC.shared.isLoaded {
                    DispatchQueue.main.async { AsusControlViewController.launch(forceFocus: true) }
                } else {
                    NSWorkspace.shared.open(URL(string: "https://github.com/XChikuX/SMCAMDProcessor/issues")!)
                }
            }
            
        } else {
            driverLoaded = true
            SystemMonitorViewController.superIOConnected = true
        }
        
        // 0.7.6 (FR-A4): The chip-ID upload to bot1.spinach.wtf was removed.
        
        chipIntelLabel.stringValue =
            String(format: NSLocalizedString("Chip ID: %X, Revision: %X, %@", comment: "SMC chip identifier, revision and driver connection status"),
                    UInt32(initRes[1] >> 8), UInt32(initRes[1] & 0xff),
                    driverLoaded ? NSLocalizedString("Connected", comment: "SMC driver connection status: connected") : NSLocalizedString("Not yet supported", comment: "SMC driver connection status: not yet supported"))
        
        if driverLoaded {
            // 0.7.6 (FR-A2): 0...numFans-1 trapped when the driver reported no fans.
            numFans = min(Int(ProcessorModel.shared.kernelGetUInt64(count: 1, selector: 91)[0]), 32)
            
            for i in 0..<numFans {
                fanNames.append(ProcessorModel.shared.kernelGetString(selector: 92, args: [UInt64(i)]))
            }
            
            fanRpms = [UInt64](repeating: 0, count: numFans)
            fanThrottles = [UInt8](repeating: 0, count: numFans)
            fanOverridden = [Bool](repeating: false, count: numFans)
            
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true, block: { (_) in
                self.updateFanRPMs()
            })
        }

        
        tableView.dataSource = self
        tableView.delegate = self
        
        tableView.sizeToFit()
        
        SystemMonitorViewController.activeSelf = self
        AppDelegate.updateDockIcon()
    }
    
    override func viewWillAppear() {
        view.window?.delegate = self
        // 0.7.7 (FR-A12): Follows the app's appearance (the scene was forced dark) and uses
        // the main window's backdrop, with a transparent title bar of the same colour.
        if let window = view.window {
            window.titlebarAppearsTransparent = true
            window.backgroundColor = Pastel.windowBackdropNS
        }
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = Pastel.surfaceNS
        tableView.enclosingScrollView?.drawsBackground = false
    }
    
    func updateFanRPMs() {
        guard numFans > 0 else { return }
        fanRpms = ProcessorModel.shared.kernelGetUInt64(count: numFans, selector: 93)
        
        let ctrls = ProcessorModel.shared.kernelGetUInt64(count: numFans, selector: 94)
        for i in 0..<min(numFans, ctrls.count) {
            fanThrottles[i] = UInt8(truncatingIfNeeded: ctrls[i] >> 8)
            fanOverridden[i] = (ctrls[i] & 0xff) == 0
        }
        tableView.reloadData()
    }
    
    private func reportRefusal(_ result: kern_return_t) {
        guard result != KERN_SUCCESS else { return }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("The Change Was Not Applied", comment: "Alert title shown when the driver refuses a fan change")
        alert.informativeText = result == kIOReturnNotPrivileged
            ? NSLocalizedString("Changing fan control needs administrator rights. Approve the driver's request, or run AMD Power Gadget as root.", comment: "Alert message shown when a fan change is refused for lack of privilege")
            : String(format: NSLocalizedString("The driver returned error 0x%08X.", comment: "Alert message with the driver's error code"), UInt32(bitPattern: result))
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        alert.runModal()
    }
    
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        return 30
    }
    
    func numberOfRows(in tableView: NSTableView) -> Int {
        return numFans
    }
    
    @IBAction func autobutton(_ sender: Any) {
        guard driverLoaded else { return }
        let result = ProcessorModel.shared.kernelSetUInt64WithResult(selector: 97, args: [0])
        updateFanRPMs()
        reportRefusal(result)
    }
    
    @IBAction func takeOffButton(_ sender: Any) {
        guard driverLoaded else { return }
        let result = ProcessorModel.shared.kernelSetUInt64WithResult(selector: 97, args: [1])
        updateFanRPMs()
        reportRefusal(result)
    }
    
    
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard let column = tableColumn?.identifier.rawValue else { return nil }
        
        if column == "fan" {
            return fanNames.indices.contains(row) ? fanNames[row] : ""
        }
        
        if column == "rpm" {
            return fanRpms.indices.contains(row) ? "\(fanRpms[row])" : "NULL"
        }
        
        if column == "override" {
            return fanOverridden.indices.contains(row) ? fanOverridden[row] : false
        }
        
        if column == "control" {
            return fanThrottles.indices.contains(row) ? fanThrottles[row] : 0
        }
        
        return 0
    }
    
    
    func tableView(_ tableView: NSTableView, setObjectValue object: Any?, for tableColumn: NSTableColumn?, row: Int) {
        guard let column = tableColumn?.identifier.rawValue, row >= 0, row < numFans,
              let number = object as? NSNumber else { return }
        
        if column == "control" {
            let thr = UInt8(max(0, min(255, round(number.doubleValue))))
            let result = ProcessorModel.shared.kernelSetUInt64WithResult(selector: 95, args: [UInt64(row), UInt64(thr)])
            updateFanRPMs()
            reportRefusal(result)
        }
        
        if column == "override" {
            if !number.boolValue {
                let result = ProcessorModel.shared.kernelSetUInt64WithResult(selector: 96, args: [UInt64(row)])
                updateFanRPMs()
                reportRefusal(result)
            }
        }
    }
}

extension SystemMonitorViewController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // 0.7.6 (FR-A6): The polling timer kept running (and kept this controller alive)
        // after the window closed.
        timer?.invalidate()
        timer = nil
        SystemMonitorViewController.activeSelf = nil
        SystemMonitorViewController.openController = nil
        AppDelegate.updateDockIcon()
    }
}
