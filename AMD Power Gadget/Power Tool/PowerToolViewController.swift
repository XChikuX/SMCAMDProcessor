//
//  PowerToolViewController.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 3/3/20.
//
//  0.7.7 (FR-A12): The main window now hosts the SwiftUI PowerToolView (it was the
//  "AMDPowerTool" storyboard scene). The window is built in code with a unified toolbar and a
//  full-size content view, so Tahoe draws its glass toolbar and the inspector pane; it follows
//  the system appearance (the storyboard forced dark mode). The sampling timer runs only while
//  the window is open, and drops to once a second (history only) while the window is hidden
//  or covered.
//
//  Speed: sizingOptions is empty, so AppKit does not ask SwiftUI for the content's ideal and
//  minimum size on every update (a full layout pass 4 times a second); the minimum size is
//  set on the window once instead.
//

import Cocoa
import SwiftUI

final class PowerToolViewController: NSHostingController<PowerToolView>, NSWindowDelegate {

    static var activeSelf: PowerToolViewController?
    private static var windowController: NSWindowController?

    private let model: PowerToolModel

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
        let controller = PowerToolViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = controller
        window.title = NSLocalizedString("AMD Power Gadget", comment: "Main window title")
        window.toolbarStyle = .unified
        // The title bar is transparent; the SwiftUI view draws the window backdrop under it
        // (pastelWindowBackground), so the title bar and the window are one colour.
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("AMDPowerGadgetMainWindow")
        window.delegate = controller
        window.contentMinSize = NSSize(width: 560, height: 520)
        // Fit a smaller screen, and open centred the first time.
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame, !window.setFrameUsingName("AMDPowerGadgetMainWindow") {
            let size = NSSize(width: min(1180, visible.width - 40), height: min(820, visible.height - 40))
            window.setContentSize(size)
            window.center()
        }
        let windowController = NSWindowController(window: window)
        Self.windowController = windowController
        windowController.showWindow(nil)
        if forceFocus {
            NSApp.activate()
            window.orderFrontRegardless()
        }
    }

    init() {
        let model = PowerToolModel()
        self.model = model
        super.init(rootView: PowerToolView(model: model))
        // The SwiftUI toolbar and title go to the NSWindow.
        sceneBridgingOptions = [.toolbars, .title]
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

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = view.window else { return }
        let visible = window.occlusionState.contains(.visible)
        model.setVisible(visible)
        ChartClock.shared.isVisible = visible
    }

    func windowWillClose(_ notification: Notification) {
        model.stopSampling()
        Self.activeSelf = nil
        Self.windowController = nil
        AppDelegate.updateDockIcon()
    }

    /// Re-reads the P-state table (called after the P-State editor closes).
    func updatePStateDef() {
        model.updatePStates()
    }
}
