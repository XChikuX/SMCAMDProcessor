//
//  AsusFanPolicy.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-AS4): Fan profiles. The firmware's Balanced / Silent / Turbo curves top out far
//  too gently for this laptop (the G14 2022 hangs from heat at 91-94 C with the stock curves:
//  Balanced is still at 69 % at 98 C, Silent at 41 %). A profile is the firmware curve of the
//  matching mode, kept below 88 C and replaced from 88 C by a steep ladder that reaches full
//  speed at 94 C, so there is a step at every 2 C between 88 and 94 and no jump.
//
//  0.7.7 (FR-AS7): Auto is different on purpose: it writes the firmware curve of the mode that
//  matches the CPU speed step, unchanged. That is the closest AsusSMC gets to handing control
//  back to the firmware: the EC follows exactly the table it would follow on its own in that
//  mode. A true hand-back does not exist - the firmware only drops a custom curve when the
//  thermal policy is written, which retunes the whole power profile (not just the fans) and
//  goes through an SMM mailbox that AsusSMC deliberately does not touch. The firmware's active
//  mode cannot be read back either, so Auto follows the CPU step the way the dropdown does.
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
    /// The steep part starts here.
    static let steepStart: UInt8 = 88
    /// Temperatures of the five tail points; the duty at each is `ladder(from:)`.
    static let tailTemperatures: [UInt8] = [88, 90, 92, 94, 96]
    /// The fan never runs slower than this at the start of the steep part.
    static let minimumDutyAtStart: Double = 72

    /// Duty of a curve at a temperature (linear between points, flat outside them).
    static func duty(of curve: AsusFanCurve, at temperature: Double) -> Double {
        let t = curve.temperatures.map { Double($0) }
        let d = curve.duties.map { Double($0) }
        guard let firstT = t.first, let lastT = t.last else { return 0 }
        if temperature <= firstT { return d[0] }
        if temperature >= lastT { return d[d.count - 1] }
        for i in 1..<t.count where temperature <= t[i] {
            let span = t[i] - t[i - 1]
            if span <= 0 { return d[i] }
            return d[i - 1] + (d[i] - d[i - 1]) * (temperature - t[i - 1]) / span
        }
        return d[d.count - 1]
    }

    /// The duties of the five tail points: the duty reached at 88 C, then +12, +22 and full
    /// speed from 94 C.
    static func ladder(from start: Double) -> [Double] {
        return [start, min(100, start + 12), min(100, start + 22), 100, 100]
    }

    /// The firmware curve with the steep tail. Always a curve the kext accepts (8 points,
    /// never decreasing, hottest point 96 C at 100 %); the base curve is returned unchanged
    /// only when it has no room for the tail.
    static func hardened(_ base: AsusFanCurve) -> AsusFanCurve {
        guard base.temperatures.count == AsusFanCurve.pointCount,
              base.duties.count == AsusFanCurve.pointCount else { return base }
        let firstTemperature = Int(base.temperatures[0])
        // Three points below the tail: the curve's first point and two interpolated ones.
        let m1 = max(66, firstTemperature + 2)
        let m2 = max(78, m1 + 4)
        guard m2 + 2 <= Int(steepStart) else { return base }
        let d0 = Double(base.duties[0])
        let d1 = max(duty(of: base, at: Double(m1)), d0)
        let d2 = max(duty(of: base, at: Double(m2)), d1)
        let d88 = max(minimumDutyAtStart, duty(of: base, at: Double(steepStart)), d2)

        var temperatures: [UInt8] = [base.temperatures[0], UInt8(m1), UInt8(m2)]
        temperatures += tailTemperatures
        var duties: [Double] = [d0, d1, d2]
        duties += ladder(from: d88)
        let curve = AsusFanCurve(temperatures: temperatures,
                                 duties: duties.map { UInt8(max(0, min(100, $0.rounded()))) })
        return curve.validationError == nil ? curve : base
    }

    /// Writes the profile's curve to every fan that has curve keys. `write` sends one curve
    /// and returns whether it was accepted. Returns how many fans were written and how many
    /// had no readable firmware curve or refused the write.
    ///
    /// Auto writes the firmware curve of `base` unchanged; the other profiles harden theirs
    /// with the steep tail. `base` is the firmware mode Auto follows, nil (or Balanced) when
    /// the CPU state is unknown.
    @discardableResult
    static func apply(_ profile: AsusFanProfile, base: AsusFanMode? = nil, asus: AsusSMC,
                      write: (AsusFan, AsusFanCurve) -> Bool) -> (written: Int, failed: Int) {
        asus.refresh()
        let mode = profile == .auto ? (base ?? .balanced) : profile.baseMode
        var written = 0
        var failed = 0
        for fan in asus.curveFans {
            guard let firmwareCurve = asus.readModeCurve(fan, mode) else { failed += 1; continue }
            let curve = profile == .auto ? firmwareCurve : hardened(firmwareCurve)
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
    /// the fan to Turbo, Automatic Speed Adjustment offers only Auto (Balanced curve), and a
    /// manual step offers that step's profile and Auto. A stored profile that the state does
    /// not allow falls back to the step's own profile, exactly like the dropdown resets.
    static func resolve(stored: AsusFanProfile, boostEnabled: Bool, automatic: Bool,
                        pState: Int?, pStateIndexes: [Int], pStateClocks: [Float])
        -> (profile: AsusFanProfile, base: AsusFanMode) {
        if boostEnabled { return (.turbo, .turbo) }
        if automatic { return (.auto, .balanced) }
        let step = stepProfile(pState: pState, pStateIndexes: pStateIndexes, pStateClocks: pStateClocks)
        let profile = [step, .auto].contains(stored) ? stored : step
        return (profile, step.baseMode)
    }
}
