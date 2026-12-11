//
//  AsusControlViewController.swift
//  AMD Power Gadget
//
//  0.7.6 (FR-AS3): "ASUS Controls" window for ASUS laptops running AsusSMC.
//  0.7.7 (FR-A12): Hosts the SwiftUI AsusControlsView (the controls were AppKit views built
//  in code). The window follows the system appearance and uses Tahoe's standard chrome; the
//  live readings are polled once a second while it is open.
//

import Cocoa
import SwiftUI

final class AsusControlViewController: NSHostingController<AsusControlsView>, NSWindowDelegate {

    static var activeSelf: AsusControlViewController?
    private static var windowController: NSWindowController?

    private let model: AsusControlsModel

    static func launch(forceFocus: Bool = false) {
        // 0.7.7 (FR-A12): One window. It is checked through the window controller, which is set
        // as soon as the window exists; activeSelf is set only once the view has loaded, so
        // clicks in quick succession (the status item, the menu) used to open a second window.
        if let window = windowController?.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            if forceFocus { window.orderFrontRegardless() }
            return
        }
        let controller = AsusControlViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = controller
        window.title = NSLocalizedString("ASUS Controls", comment: "Title of the ASUS charge limit and fan curve window")
        window.toolbarStyle = .unified
        // The title bar is transparent; the SwiftUI view draws the window backdrop under it
        // (pastelWindowBackground), so the title bar and the window are one colour.
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = controller
        window.contentMinSize = NSSize(width: 600, height: 420)
        // 0.7.7 (FR-AS6): Never taller than the screen; the form scrolls.
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            window.setContentSize(NSSize(width: 700, height: min(760, visible.height - 90)))
        }
        let windowController = NSWindowController(window: window)
        Self.windowController = windowController
        windowController.showWindow(nil)
        window.center()
        if forceFocus {
            NSApp.activate()
            window.orderFrontRegardless()
        }
    }

    init() {
        let model = AsusControlsModel()
        self.model = model
        super.init(rootView: AsusControlsView(model: model))
        sceneBridgingOptions = [.toolbars, .title]
        // 0.7.7 (FR-A12): No ideal-size layout pass on every update; the minimum size is
        // set on the window.
        sizingOptions = []
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        Self.activeSelf = self
        AppDelegate.updateDockIcon()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        model.startSampling()
    }

    func windowWillClose(_ notification: Notification) {
        model.stopSampling()
        Self.activeSelf = nil
        Self.windowController = nil
        AppDelegate.updateDockIcon()
    }
}
