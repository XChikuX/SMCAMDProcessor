//
//  AppDelegate.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 2/22/20.
//

import Cocoa
import ServiceManagement

// 0.7.6 (FR-AS2): The entry point is main.swift (it handles the elevated AsusSMC write
// before AppKit starts); Main.storyboard still instantiates this delegate.
class AppDelegate: NSObject, NSApplicationDelegate {

    var mbController: StatusbarController?
    
    @IBOutlet weak var statusbarToggle: NSMenuItem!
    @IBOutlet weak var startAtLoginToggle: NSMenuItem!
    
    
    @IBAction func openPage(_ sender: Any) {
        NSWorkspace.shared.open(URL(string: "https://github.com/XChikuX/SMCAMDProcessor")!)
    }
    
    // 0.7.7 (FR-A10): Power Gadget and Power Tool are one window now.
    @IBAction func gadget(_ sender: Any) {
        PowerToolViewController.launch()
    }
    
    static func haveActiveWindows() -> Bool {
        if !UserDefaults.standard.bool(forKey: "statusbarenabled") {return true}
        
        return PowerToolViewController.activeSelf != nil
            || SystemMonitorViewController.activeSelf != nil
            || AsusControlViewController.activeSelf != nil
    }
    
    static func updateDockIcon() {
        NSApplication.shared.setActivationPolicy(haveActiveWindows() ? .regular : .accessory)
    }
    
    @IBAction func toggleStatusBar(_ sender: Any) {
        applyStatusBarSwitch(enabled: statusbarToggle.state == .off)
    }
    
    @IBAction func startAtLogin(_ sender: Any) {
        applyStartAtLogin(enabled: startAtLoginToggle.state == .off)
    }
    
    @IBAction func sysmonitor(_ sender: Any) {
        SystemMonitorViewController.launch()
    }
    
    @objc func asusControls(_ sender: Any) {
        AsusControlViewController.launch(forceFocus: true)
    }
    
    /// 0.7.6 (FR-AS3): On ASUS laptops running AsusSMC, add "ASUS Controls…" to the main
    /// menu, right after the item that opens the fan window.
    /// 0.7.7 (FR-A11): ...and hide "SMC Fans", which has nothing to show there.
    private func addAsusMenuItem() {
        guard AsusSMC.shared.isLoaded, let mainMenu = NSApp.mainMenu else { return }
        func find(in menu: NSMenu) -> (NSMenu, Int)? {
            for (index, item) in menu.items.enumerated() {
                if item.action == #selector(sysmonitor(_:)) { return (menu, index) }
                if let submenu = item.submenu, let hit = find(in: submenu) { return hit }
            }
            return nil
        }
        let item = NSMenuItem(title: NSLocalizedString("ASUS Controls…", comment: "Menu item opening the ASUS charge limit and fan curve window"),
                              action: #selector(asusControls(_:)), keyEquivalent: "")
        item.target = self
        if let (menu, index) = find(in: mainMenu) {
            menu.items[index].isHidden = true
            menu.insertItem(item, at: index + 1)
        } else if let firstMenu = mainMenu.items.first?.submenu {
            firstMenu.addItem(item)
        }
    }
    
    /// 0.7.7 (FR-A12): Clicking the Dock icon (or opening the app again) shows the main window
    /// when no window is visible, instead of doing nothing; with one open it is left alone.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { PowerToolViewController.launch(forceFocus: true) }
        return true
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        
        // 0.7.7 (FR-A12): "usetranslucency" is gone with the "Use Aqua Translucent" menu item;
        // the SwiftUI windows use the pastel theme, in the appearance chosen in the main window
        // (System, Light or Dark; Theme.swift).
        let keyDefaults = [
            "statusbarenabled": true,
            "startAtLogin": false,
            "startAtLoginAsked": false
        ]
        
        UserDefaults.standard.register(defaults: keyDefaults)
        AppAppearance.applyStored()
        
        let sb = UserDefaults.standard.bool(forKey: "statusbarenabled")
        let sl = UserDefaults.standard.bool(forKey: "startAtLogin")
        
        if !UserDefaults.standard.bool(forKey: "startAtLoginAsked") {
            askStartup()
            UserDefaults.standard.set(true, forKey: "startAtLoginAsked")
        } else { applyStartAtLogin(enabled: sl) }
        
        applyStatusBarSwitch(enabled: sb)
        addAsusMenuItem()
        
        
        if !sb {
            PowerToolViewController.launch()
        }
    
    }
    
    func askStartup() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Startup at login?", comment: "Title of the alert asking whether to start the app at login")
        alert.informativeText = NSLocalizedString("Start AMD Power Gadget at login? You can change this in Appearance.", comment: "Message of the alert asking whether to start the app at login")
        alert.alertStyle = .critical
        alert.addButton(withTitle: NSLocalizedString("Yes", comment: "Button title to enable starting the app at login"))
        alert.addButton(withTitle: NSLocalizedString("No", comment: "Button title to decline starting the app at login"))
        let res = alert.runModal()
        
        if res == .alertFirstButtonReturn {
            applyStartAtLogin(enabled: true)
        }
        
        if res == .alertSecondButtonReturn {
            applyStartAtLogin(enabled: false)
        }
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        // Insert code here to tear down your application
        // Only tear down the driver if it was already initialized. Touching
        // ProcessorModel.shared here would force its lazy initialization to run
        // while the app is terminating, which re-enters the very dispatch_once
        // that is still in flight and traps with SIGILL.
        if ProcessorModel.isInitialized {
            ProcessorModel.shared.closeDriver()
        }
    }
    
    func applyStatusBarSwitch(enabled: Bool) {
        statusbarToggle.state = enabled ? .on : .off
        if enabled {
            if mbController == nil {
                mbController = StatusbarController()
                AppDelegate.updateDockIcon()
            }
        } else {
            mbController?.dismiss()
            mbController = nil
        }
        
        UserDefaults.standard.set(enabled, forKey: "statusbarenabled")
    }
    
    func applyStartAtLogin(enabled: Bool) {
        startAtLoginToggle.state = enabled ? .on : .off
        UserDefaults.standard.set(enabled, forKey: "startAtLogin")
        SMLoginItemSetEnabled("wtf.spinach.APGLaunchHelper" as CFString, enabled)
    }
}

