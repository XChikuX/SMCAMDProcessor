//
//  AppDelegate.swift
//  APGLaunchHelper
//
//  Created by trulyspinach on 7/30/21.
//

import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        let runningApps = NSWorkspace.shared.runningApplications
        let isRunning = runningApps.contains {
            $0.bundleIdentifier == "wtf.spinach.AMD-Power-Gadget"
        }
        
        // 0.7.6 (FR-H1): Quit when the app is already running; the helper used to stay
        // resident for the whole session in that case.
        if isRunning {
            NSApp.terminate(nil)
            return
        }
        
        do {
            var path = URL(fileURLWithPath: Bundle.main.bundlePath as String)
        
            for _ in 1...4 {
                path = path.deletingLastPathComponent()
            }
            
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: path, configuration: config) { instance, e in
                exit(0)
            }
        }
        
    }

}

