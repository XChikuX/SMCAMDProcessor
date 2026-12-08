//
//  PStateEditorViewController.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 3/10/20.
//

import Cocoa

class PStateEditorViewController: NSViewController, NSTableViewDelegate, NSTableViewDataSource {

    var data : [[String: UInt32]] = []
    // 0.7.6 (FR-A7): The raw MSR values the rows were loaded from. Bits the editor does not
    // show (reserved bits 62:33) are carried over from here instead of being written as zero.
    var raw : [UInt64] = []
    
    var changed = false
    
    // Field widths (PStateDef layout, coreboot soc/amd/*/include/soc/msr.h).
    // CpuVid is shown as 9 bits: VID[7:0] in bits 21:14 plus VID[8] in bit 32, which SVI3
    // parts use and SVI2 parts keep at zero.
    private static let fieldMax : [String: UInt32] = [
        "enabled": 1, "IddDiv": 0x3, "IddValue": 0xff, "CpuVid": 0x1ff, "CpuDfsId": 0x3f, "CpuFid": 0xff
    ]
    private static let preservedMask : UInt64 = 0x7FFFFFFE00000000 // bits 62:33
    
    @IBOutlet weak var tableView: NSTableView!
    
    override func viewDidLoad() {
        super.viewDidLoad()
        // Do view setup here.
        
        tableView.dataSource = self
        tableView.delegate = self
        
        tableView.sizeToFit()
        
        loadFromDriver()
    }
    
    private func loadFromDriver() {
        raw = ProcessorModel.shared.getPStateDef()
        data = raw.map({value2Dict(v: $0)})
    }
    
    func value2Dict(v : UInt64) -> [String: UInt32]{
        var r = [String: UInt32]()
        
        r["enabled"] = UInt32(v >> 63)
        r["IddDiv"] = UInt32((v >> 30) & 0x3)
        r["IddValue"] = UInt32((v >> 22) & 0xff)
        r["CpuVid"] = UInt32((v >> 14) & 0xff) | (UInt32((v >> 32) & 0x1) << 8)
        // CpuDfsId is bits [13:8] — six bits, same mask the kernel uses.
        r["CpuDfsId"] = UInt32((v >> 8) & 0x3f)
        r["CpuFid"] = UInt32(v & 0xff)

        
        return r
    }

    func dict2Value(d : [String: UInt32], base : UInt64 = 0) -> UInt64 {
        var r : UInt64 = base & Self.preservedMask
        
        r |= (UInt64(d["enabled"] ?? 0) & 0x1) << 63
        r |= (UInt64(d["IddDiv"] ?? 0) & 0x3) << 30
        r |= (UInt64(d["IddValue"] ?? 0) & 0xff) << 22
        r |= (UInt64(d["CpuVid"] ?? 0) & 0xff) << 14
        r |= ((UInt64(d["CpuVid"] ?? 0) >> 8) & 0x1) << 32
        r |= (UInt64(d["CpuDfsId"] ?? 0) & 0x3f) << 8
        r |= UInt64(d["CpuFid"] ?? 0) & 0xff
        
        return r
    }
    
    private func rowValues() -> [UInt64] {
        return data.enumerated().map { index, row in
            dict2Value(d: row, base: index < raw.count ? raw[index] : 0)
        }
    }
    
    // Core frequency in MHz = 200 * CpuFid / CpuDfsId (families 17h/19h).
    func dict2Speed(v : [String: UInt32]) -> Float{
        let dfs = v["CpuDfsId"] ?? 0
        guard dfs != 0 else { return 0 }
        return Float(v["CpuFid"] ?? 0) / Float(dfs) * 200.0
    }
    
    func speed2Dict(v : [String: UInt32], speed : UInt32) -> [String: UInt32] {
        var nd = v
        let targetFid = Float(speed) / 200.0 * Float(v["CpuDfsId"] ?? 0)
        // CpuFid is 8 bits; a NaN or out-of-range value used to trap in UInt32().
        nd["CpuFid"] = targetFid.isFinite ? UInt32(max(0, min(255, targetFid))) : (v["CpuFid"] ?? 0)
        
        return nd
    }
    
    func scale2Speed(scale : Float) -> UInt32 {
        guard let first = data.first, scale.isFinite, scale > 0 else { return 0 }
        let speed = dict2Speed(v: first) * scale
        return speed.isFinite && speed > 0 ? UInt32(min(speed, Float(UInt32.max))) : 0
    }
    
    func dict2scale(v : [String: UInt32]) -> Float{
        guard let first = data.first else { return 0 }
        let base = dict2Speed(v: first)
        return base > 0 ? dict2Speed(v: v) / base : 0
    }
    
    func numberOfRows(in tableView: NSTableView) -> Int {
        // 0.7.6 (FR-A7): Was a constant 8, which crashed when the table was not read.
        return data.count
    }
    
    @IBAction func apply(_ sender: Any) {
        guard data.count == 8 else { return }
        let arr = rowValues()
        let err = ProcessorModel.shared.setPState(def: arr)
        if err == Int(kIOReturnNotPrivileged) {
            alertNoPrivilege()
        } else if err == Int(kIOReturnBadArgument) {
            // 0.7.6 (FR-A7): The driver now validates the table before writing anything.
            alertPStateRejected()
        } else if err == Int(kIOReturnNotReady) {
            alertSimple(title: NSLocalizedString("Unable to Set PStateDef", comment: "Alert title shown when applying P-State settings fails"),
                        message: NSLocalizedString("The driver has not finished reading the firmware P-State table yet. Try again in a few seconds.", comment: "Alert message shown when the firmware P-State table is not available yet"))
        } else if err != 0 {
            // The driver attempted the write but the readback verification
            // failed — not an authorization problem, so do not show the
            // "run as root / -amdpnopchk" alert for it.
            alertPStateVerifyFailed()
        } else {
            loadFromDriver()
            tableView.reloadData()
            changed = false
        }
    }
    
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        return 24
    }
    
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard let column = tableColumn?.identifier.rawValue, data.indices.contains(row) else { return nil }
        
        if column == "id"{
            return row
        }
        
        if column == "speed"{
            return dict2Speed(v: data[row])
        }
        
        if column == "scale"{
            return dict2scale(v: data[row])
        }
        
        return String(format: "%X", data[row][column] ?? 0)
    }
    
    func tableView(_ tableView: NSTableView, setObjectValue object: Any?, for tableColumn: NSTableColumn?, row: Int) {
        guard let column = tableColumn?.identifier.rawValue, data.indices.contains(row) else { return }
        if column == "enabled"{
            let value : UInt32
            if let number = object as? NSNumber {
                value = number.boolValue ? 1 : 0
            } else if let text = object as? String, let parsed = UInt32(text, radix: 16), parsed <= 1 {
                value = parsed
            } else {
                alertInvalidInput(column: column)
                return
            }
            data[row]["enabled"] = value
            changed = true
        } else if column == "scale"{
            if row == 0 {
                return
            }
            guard let number = object as? NSNumber else { return }
            data[row] = speed2Dict(v: data[row], speed: scale2Speed(scale: number.floatValue))
            changed = true
            tableView.reloadData(forRowIndexes: IndexSet(arrayLiteral: row), columnIndexes: IndexSet(6...8))
            
        } else {
            // 0.7.6 (FR-A7): Reject values wider than the field; they used to be masked
            // silently, so a typo could write a completely different value.
            if let text = object as? String, let v = UInt32(text, radix: 16),
               let limit = Self.fieldMax[column], v <= limit {
                data[row][column] = v
                changed = true
            } else {
                alertInvalidInput(column: column)
            }
        }
    }
    
    func alertInvalidInput(column : String){
        var message = NSLocalizedString("Please type in numbers in hexadecimal.", comment: "Alert message shown when a non-hexadecimal value is entered")
        if let limit = Self.fieldMax[column] {
            message += " " + String(format: NSLocalizedString("The largest value for %@ is %X.", comment: "Alert detail with the largest value a P-State field accepts"), column, limit)
        }
        alertSimple(title: NSLocalizedString("Invalid Input", comment: "Alert title shown when a non-hexadecimal value is entered"), message: message)
    }
    
    func alertSimple(title : String, message : String){
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        presentAlert(alert)
    }
    
    private func presentAlert(_ alert : NSAlert){
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }
    
    func alertPStateRejected(){
        alertSimple(title: NSLocalizedString("PStateDef Was Rejected", comment: "Alert title shown when the driver refuses a P-State table"),
                    message: NSLocalizedString("""
        The driver refused this table and wrote nothing. Each enabled P-State must use a valid \
        divisor (CpuDfsId 08-1A, or an even value up to 3E) and a CpuVid inside the range the \
        firmware's own P-States use. The system log has the exact reason.
        """, comment: "Alert message shown when the driver refuses a P-State table"))
    }
    
    func alertNoPrivilege(){
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Unable to Set PStateDef", comment: "Alert title shown when applying P-State settings fails")
        alert.informativeText = NSLocalizedString("""
        Action was denied as current user does not have enough privilege,
        or was canceled by current user.


        Run AMD Power Gadget as root user or disable privilege check with boot-arg '-amdpnopchk'

        Otherwise, click 'Once' in the warning message to allow this change.
        """, comment: "Alert message shown when applying P-State settings fails")
        alert.alertStyle = .critical
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        presentAlert(alert)
    }
    
    func alertPStateVerifyFailed(){
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("PStateDef Was Not Verified", comment: "Alert title shown when the driver could not read the P-State table back after writing it")
        alert.informativeText = NSLocalizedString("""
        The driver wrote the P-State table, but reading it back did not match the requested values,
        so the write is reported as failed. The cached table was left unchanged; the CPU may now
        hold a partially applied table.

        Re-apply the settings, or reboot to return to the firmware defaults.
        """, comment: "Alert message shown when P-State write verification fails")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
        presentAlert(alert)
    }

    @IBAction func revert(_ sender: Any) {
        ProcessorModel.shared.refreshPStateDef()
        loadFromDriver()
        tableView.reloadData()
        changed = false
    }
    
    @IBAction func close(_ sender: Any) {
        if !changed{
            closeActually()
            return
        }
        
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Your changes will not be saved", comment: "Alert title shown when closing the P-State editor with unsaved changes")
        alert.informativeText = NSLocalizedString("Click apply to save changes before closing this window.", comment: "Alert message shown when closing the P-State editor with unsaved changes")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Button title to cancel closing the window"))
        alert.addButton(withTitle: NSLocalizedString("Close without saving", comment: "Button title to close the window discarding changes"))
        guard let window = view.window else { closeActually(); return }
        alert.beginSheetModal(for: window) { (res) in
            if res == NSApplication.ModalResponse.alertSecondButtonReturn {
                self.closeActually()
            }
        }
    }
    
    func closeActually() {
        if let vc = presentingViewController as? PowerToolViewController{
            vc.updatePStateDef()
        }
        
        presentingViewController?.dismiss(self)
    }
    
    // 0.7.6 (FR-A7): Import validates the file (it force-cast any plist to [UInt64] and
    // crashed on anything else, and accepted any number of entries); export no longer
    // crashes when the save panel is cancelled. Imported rows are not applied until the
    // user clicks Apply, so the import marks the table as changed.
    @IBAction func `import`(_ sender: Any) {
        let op = NSOpenPanel()
        op.allowedFileTypes = ["pstate"]
        guard op.runModal() == .OK, let url = op.url else {
            return
        }
        
        guard let list = NSArray(contentsOf: url) as? [NSNumber], list.count == 8 else {
            alertSimple(title: NSLocalizedString("Invalid P-State File", comment: "Alert title shown when an imported P-State file cannot be used"),
                        message: NSLocalizedString("The file must contain exactly 8 P-State definitions saved by this application.", comment: "Alert message shown when an imported P-State file cannot be used"))
            return
        }
        let values = list.map { $0.uint64Value }

        // Keep the live table's reserved bits; only the fields the editor shows come from the file.
        data = values.map({value2Dict(v: $0)})
        changed = true
        tableView.reloadData()
    }
    
    @IBAction func export(_ sender: Any) {
        let op = NSSavePanel()
        op.isExtensionHidden = false
        op.allowedFileTypes = ["pstate"]
        
        guard op.runModal() == .OK, let url = op.url else {
            return
        }
        
        let arr = rowValues().map { NSNumber(value: $0) }
        if !(arr as NSArray).write(to: url, atomically: true) {
            alertSimple(title: NSLocalizedString("Export Failed", comment: "Alert title shown when the P-State file cannot be written"),
                        message: url.path)
        }
    }
}
