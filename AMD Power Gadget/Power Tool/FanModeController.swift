//
//  FanModeController.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-AS5): The fan dropdown of the main Power Tool window and the small round button
//  that opens the full fan control window. The dropdown only offers the fan profiles that fit
//  the CPU choice:
//    3300 MHz (fastest step)  -> Turbo        2640 MHz (middle step) -> Balanced
//    1600 MHz (slowest step)  -> Silent       Automatic Speed Adjustment on -> Auto
//    Core Performance Boost on -> Turbo, locked until boost is turned off
//

import Cocoa

/// The round button with a "window with an arrow" glyph that opens the fan control window.
final class FanWindowButton: NSButton {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        image = FanWindowButton.glyph()
        if #available(macOS 10.14, *) { contentTintColor = NSColor(white: 0.92, alpha: 1) }
        wantsLayer = true
        layer?.cornerRadius = frameRect.height / 2
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.35).cgColor
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        toolTip = NSLocalizedString("Open the fan control window", comment: "Tooltip of the button that opens the fan control window")
        setAccessibilityLabel(NSLocalizedString("Open the fan control window", comment: "Accessibility label of the button that opens the fan control window"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor(white: 1, alpha: isHighlighted ? 0.22 : 0.06).cgColor
    }

    override var isHighlighted: Bool {
        didSet { layer?.backgroundColor = NSColor(white: 1, alpha: isHighlighted ? 0.22 : 0.06).cgColor }
    }

    /// A square with an open top-right corner and an arrow leaving through it.
    private static func glyph() -> NSImage {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { _ in
            let box = NSBezierPath()
            box.move(to: NSPoint(x: 6, y: 12))
            box.line(to: NSPoint(x: 2.5, y: 12))
            box.line(to: NSPoint(x: 2.5, y: 2.5))
            box.line(to: NSPoint(x: 11.5, y: 2.5))
            box.line(to: NSPoint(x: 11.5, y: 6.5))
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 6.5, y: 7))
            arrow.line(to: NSPoint(x: 12.5, y: 13))
            arrow.move(to: NSPoint(x: 8.5, y: 13))
            arrow.line(to: NSPoint(x: 12.5, y: 13))
            arrow.line(to: NSPoint(x: 12.5, y: 9))
            NSColor.black.setStroke()
            for path in [box, arrow] {
                path.lineWidth = 1.4
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

final class FanModeController: NSObject {
    /// What the CPU settings allow.
    enum Context: Equatable {
        case boost                      // Core Performance Boost on
        case automatic                  // Automatic Speed Adjustment on
        case step(AsusFanProfile)       // a manual speed step; the profile that matches it
    }

    private let popup: NSPopUpButton
    private let windowButton: FanWindowButton
    private var context: Context = .automatic
    private var offered: [AsusFanProfile] = []
    private var applied: AsusFanProfile?
    private var chosen: AsusFanProfile?
    private let openWindow: () -> Void

    /// Replaces the storyboard's disabled pop-up and "Fan Control" button in `parent`.
    init?(in parent: NSView, openWindow: @escaping () -> Void) {
        func find<T: NSView>(_ type: T.Type, in view: NSView, where match: (T) -> Bool) -> T? {
            if let hit = view as? T, match(hit) { return hit }
            for sub in view.subviews { if let hit = find(type, in: sub, where: match) { return hit } }
            return nil
        }
        guard let popup = find(NSPopUpButton.self, in: parent, where: { $0.numberOfItems > 0 }),
              let host = popup.superview else { return nil }
        self.popup = popup
        self.openWindow = openWindow

        let oldButton = find(NSButton.self, in: parent, where: { !($0 is NSPopUpButton) && $0.title == "Fan Control" })
        oldButton?.removeFromSuperview()

        // Same top edge as before; the pop-up gets room for "Fan: Balanced" and the round
        // button sits at the right edge.
        let frame = popup.frame
        let right = frame.maxX
        let button = FanWindowButton(frame: NSRect(x: right - 25, y: frame.minY, width: 25, height: 25))
        button.autoresizingMask = popup.autoresizingMask
        popup.frame = NSRect(x: right - 25 - 8 - 116, y: frame.minY, width: 116, height: frame.height)
        windowButton = button
        super.init()
        host.addSubview(button)
        button.target = self
        button.action = #selector(windowButtonPressed(_:))

        popup.pullsDown = false
        popup.target = self
        popup.action = #selector(popupChanged(_:))
        popup.toolTip = NSLocalizedString("Fan profile. The choices follow the CPU speed setting.", comment: "Tooltip of the fan profile pop-up")
        popup.isHidden = !AsusSMC.shared.hasFanCurve
        reload()
    }

    @objc private func windowButtonPressed(_ sender: Any) { openWindow() }

    @objc private func popupChanged(_ sender: Any) {
        let index = popup.indexOfSelectedItem
        guard offered.indices.contains(index) else { return }
        chosen = offered[index]
        apply(offered[index])
    }

    /// Call whenever the CPU choice changes (and once at start with `apply: false`).
    func setContext(_ newContext: Context, apply shouldApply: Bool) {
        let changed = newContext != context
        context = newContext
        reload()
        if shouldApply, changed || applied != chosen, let profile = chosen { apply(profile) }
    }

    private func reload() {
        switch context {
        case .boost: offered = [.turbo]
        case .automatic: offered = [.auto]
        // 0.7.7 (FR-AS8): A manual step allows only its own profile (no Auto alternative).
        case .step(let profile): offered = [profile]
        }
        if chosen == nil || !offered.contains(chosen!) { chosen = offered[0] }
        popup.removeAllItems()
        for profile in offered {
            let suffix = context == .boost ? NSLocalizedString(" (Boost)", comment: "Fan profile suffix while Core Performance Boost is on") : ""
            popup.addItem(withTitle: String(format: NSLocalizedString("Fan: %@", comment: "Fan profile pop-up item"), profile.title) + suffix)
        }
        if let chosen = chosen, let index = offered.firstIndex(of: chosen) { popup.selectItem(at: index) }
        popup.isEnabled = context != .boost
    }

    /// The firmware mode Auto follows: Balanced (Auto is offered only while Automatic Speed
    /// Adjustment is on).
    private var autoBase: AsusFanMode { .balanced }

    private func apply(_ profile: AsusFanProfile) {
        guard AsusSMC.shared.hasFanCurve else { return }
        var failure: String?
        switch PrivilegedHelper.send("FAN \(profile.rawValue)") {
        case .ok:
            applied = profile
        case .refused(let message):
            failure = message
        case .unavailable:
            // No helper (declined or not installable): write the curves with a password each.
            var cancelled = false
            let outcome = AsusFanPolicy.apply(profile, base: autoBase, asus: AsusSMC.shared) { fan, curve in
                switch AsusSMC.shared.setFanCurve(curve, for: fan) {
                case .ok: return true
                case .cancelled: cancelled = true; return false
                case .failed(let message): failure = message; return false
                }
            }
            if outcome.written > 0 && outcome.failed == 0 { applied = profile }
            else if !cancelled && failure == nil { failure = NSLocalizedString("The fan curves could not be read.", comment: "Fan profile error") }
        }
        if let failure = failure {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("The Fan Profile Was Not Applied", comment: "Alert title when a fan profile could not be applied")
            alert.informativeText = failure
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Done", comment: "Button title to close the alert"))
            alert.runModal()
        }
    }
}
