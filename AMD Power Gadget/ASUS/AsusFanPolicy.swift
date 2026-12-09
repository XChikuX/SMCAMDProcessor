//
//  AsusFanPolicy.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-AS4): Fan profiles. A profile names the firmware curve to use: Silent, Balanced
//  or Turbo (Auto follows Balanced). The CPU setting picks the profile (see resolve()).
//
//  0.7.7 (FR-AS9): The curves are tuned in AsusSMC itself, which reports them in FC0R-FC2R
//  and FG0R-FG2R; a profile writes them to FCST/FGST unchanged. The app used to replace
//  everything above 88 C with its own steep tail (FR-AS8); that is gone, so what AsusSMC
//  reports is exactly what the fans run.
//

import Foundation

/// What the fan dropdown and the helper call a fan mode.
enum AsusFanProfile: String, CaseIterable {
    case auto, silent, balanced, turbo

    /// The firmware curve the profile is built from. Auto has no fixed one: it follows the
    /// mode matching the CPU setting (AsusFanPolicy.stepProfile); this is the fallback when
    /// no CPU state is known.
    var baseMode: AsusFanMode {
        switch self {
        case .silent: return .silent
        case .turbo: return .turbo
        case .balanced, .auto: return .balanced
        }
    }

    var title: String {
        switch self {
        case .auto: return NSLocalizedString("Auto", comment: "Fan profile")
        case .silent: return NSLocalizedString("Silent", comment: "Fan profile")
        case .balanced: return NSLocalizedString("Balanced", comment: "Fan profile")
        case .turbo: return NSLocalizedString("Turbo", comment: "Fan profile")
        }
    }
}

enum AsusFanPolicy {
    /// Writes the profile's curve to every fan that has curve keys: the curve AsusSMC reports
    /// for the matching mode, unchanged (FR-AS9). `write` sends one curve and returns whether
    /// it was accepted. Returns how many fans were written and how many had no readable curve
    /// or refused the write. `base` is the mode Auto follows, nil (or Balanced) when the CPU
    /// state is unknown.
    @discardableResult
    static func apply(_ profile: AsusFanProfile, base: AsusFanMode? = nil, asus: AsusSMC,
                      write: (AsusFan, AsusFanCurve) -> Bool) -> (written: Int, failed: Int) {
        asus.refresh()
        let mode = profile == .auto ? (base ?? .balanced) : profile.baseMode
        var written = 0
        var failed = 0
        for fan in asus.curveFans {
            guard let curve = asus.readModeCurve(fan, mode) else { failed += 1; continue }
            if write(fan, curve) { written += 1 } else { failed += 1 }
        }
        return (written, failed)
    }

    // MARK: - CPU state mapping (0.7.7, FR-AS7)

    /// The profile that matches the CPU speed step: the fastest firmware-defined state is
    /// Turbo, the slowest Silent, anything between Balanced; Balanced when the step is
    /// unknown or the only one. The Power Tool's dropdown and the helper daemon at boot use
    /// the same mapping.
    static func stepProfile(pState: Int?, pStateIndexes: [Int], pStateClocks: [Float]) -> AsusFanProfile {
        guard let pState = pState,
              let position = pStateIndexes.firstIndex(of: pState),
              pStateClocks.indices.contains(position),
              let fastest = pStateClocks.max(), let slowest = pStateClocks.min(),
              fastest != slowest else { return .balanced }
        let clock = pStateClocks[position]
        return clock == fastest ? .turbo : (clock == slowest ? .silent : .balanced)
    }

    /// The profile and Auto base the live CPU state calls for, for the helper daemon at boot
    /// and after wake. Same rules as the Power Tool's dropdown: Core Performance Boost locks
    /// the fan to Turbo, Automatic Speed Adjustment means Auto (Balanced curve), and a manual
    /// step means that step's profile only (3300 Turbo, 2640 Balanced, 1600 Silent).
    static func resolve(boostEnabled: Bool, automatic: Bool,
                        pState: Int?, pStateIndexes: [Int], pStateClocks: [Float])
        -> (profile: AsusFanProfile, base: AsusFanMode) {
        if boostEnabled { return (.turbo, .turbo) }
        if automatic { return (.auto, .balanced) }
        let step = stepProfile(pState: pState, pStateIndexes: pStateIndexes, pStateClocks: pStateClocks)
        return (step, step.baseMode)
    }
}
