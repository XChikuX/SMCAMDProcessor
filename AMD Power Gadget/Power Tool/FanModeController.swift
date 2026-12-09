//
//  FanModeController.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-AS5): Chooses the ASUS fan profile that fits the CPU choice and applies it:
//    3300 MHz (fastest step)  -> Turbo        2640 MHz (middle step) -> Balanced
//    1600 MHz (slowest step)  -> Silent       Automatic Speed Adjustment on -> Auto
//    Core Performance Boost on -> Turbo, locked until boost is turned off
//
//  0.7.7 (FR-A12): The pop-up and the round window button moved into the SwiftUI main window;
//  this type keeps only the logic (unchanged), and reports failures instead of showing alerts.
//

import Foundation

final class FanModeController {
    /// What the CPU settings allow.
    enum Context: Equatable {
        case boost                      // Core Performance Boost on
        case automatic                  // Automatic Speed Adjustment on
        case step(AsusFanProfile)       // a manual speed step; the profile that matches it
    }

    private(set) var context: Context = .automatic
    private(set) var offered: [AsusFanProfile] = [.auto]
    private(set) var applied: AsusFanProfile?
    private(set) var chosen: AsusFanProfile?

    /// Whether the laptop exposes AsusSMC fan curves at all.
    var isAvailable: Bool { AsusSMC.shared.hasFanCurve }
    /// The profile can be re-applied by hand except while boost locks it.
    var isLocked: Bool { context == .boost }

    /// "Turbo (Boost)", "Balanced", ...
    var title: String {
        let name = (chosen ?? offered.first ?? .auto).title
        return context == .boost
            ? name + NSLocalizedString(" (Boost)", comment: "Fan profile suffix while Core Performance Boost is on")
            : name
    }

    init() { reload() }

    /// Call whenever the CPU choice changes (and once at start with `apply: false`).
    /// Returns an error message when the profile could not be applied.
    @discardableResult
    func setContext(_ newContext: Context, apply shouldApply: Bool) -> String? {
        let changed = newContext != context
        context = newContext
        reload()
        if shouldApply, changed || applied != chosen, let profile = chosen { return apply(profile) }
        return nil
    }

    /// Applies the chosen profile again (the old pop-up did this when its item was picked).
    @discardableResult
    func reapply() -> String? {
        guard let profile = chosen else { return nil }
        return apply(profile)
    }

    private func reload() {
        switch context {
        case .boost: offered = [.turbo]
        case .automatic: offered = [.auto]
        // 0.7.7 (FR-AS8): A manual step allows only its own profile (no Auto alternative).
        case .step(let profile): offered = [profile]
        }
        if chosen == nil || !offered.contains(chosen!) { chosen = offered[0] }
    }

    /// The firmware mode Auto follows: Balanced (Auto is offered only while Automatic Speed
    /// Adjustment is on).
    private var autoBase: AsusFanMode { .balanced }

    private func apply(_ profile: AsusFanProfile) -> String? {
        guard AsusSMC.shared.hasFanCurve else { return nil }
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
        return failure
    }
}
