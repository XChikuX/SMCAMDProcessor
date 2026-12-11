//
//  Theme.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A12): The pastel look of the SwiftUI windows and the Light / Dark / System
//  choice.
//
//  - The pastel is kept subtle: the backdrop and cards are near-neutral greys, and colour
//    lives in the data, the card titles and the selected controls. Every colour is dynamic: a
//    softened hue in dark mode, a deeper shade in light mode so lines and titles keep their
//    contrast. Increase Contrast gets the strongest shade in both modes.
//  - The window background is a static gradient drawn once, never animated. It also covers
//    the transparent title bar, so the title bar and the window are one colour.
//  - Cards are content, not glass: a translucent neutral surface with a faint top wash of the
//    card's hue. The glass speed bar refracts the cards scrolling under it.
//  - The appearance choice is stored in UserDefaults ("appearance") and applied to the whole
//    app (NSApp.appearance), so every window, menu and sheet follows it.
//

import AppKit
import SwiftUI

// MARK: - Appearance choice

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let defaultsKey = "appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return NSLocalizedString("System", comment: "Appearance option: follow the system setting")
        case .light: return NSLocalizedString("Light", comment: "Appearance option: always light")
        case .dark: return NSLocalizedString("Dark", comment: "Appearance option: always dark")
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    static var current: AppAppearance {
        AppAppearance(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system
    }

    /// Applies the stored choice to the whole app. Call at launch and after a change.
    static func applyStored() {
        switch current {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    static func choose(_ appearance: AppAppearance) {
        UserDefaults.standard.set(appearance.rawValue, forKey: defaultsKey)
        applyStored()
    }
}

// MARK: - Palette

enum Pastel {
    /// A colour that resolves per appearance: `light` on the pale background, `dark` on the
    /// dark one, `contrast` (both modes) under Increase Contrast.
    static func dynamic(light: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil) -> Color {
        Color(nsColor: dynamicNSColor(light: light, dark: dark, contrastLight: contrastLight, contrastDark: contrastDark))
    }

    static func dynamicNSColor(light: UInt32, dark: UInt32, contrastLight: UInt32? = nil, contrastDark: UInt32? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua?: return NSColor(hex: dark)
            case .accessibilityHighContrastAqua?: return NSColor(hex: contrastLight ?? light)
            case .accessibilityHighContrastDarkAqua?: return NSColor(hex: contrastDark ?? dark)
            default: return NSColor(hex: light)
            }
        }
    }

    // AppKit windows (SMC Fans): the backdrop as one flat colour, and the card surface.
    static let windowBackdropNS = dynamicNSColor(light: 0xE6E2D7, dark: 0x1D1E23, contrastLight: 0xFFFFFF, contrastDark: 0x000000)
    static let surfaceNS        = dynamicNSColor(light: 0xF3F0E8, dark: 0x25262B, contrastLight: 0xFFFFFF, contrastDark: 0x1A1A1A)

    // Metric hues: softened, not candy. Surfaces are neutral, so the colour lives only in the
    // data, the card titles and the selected controls. Light mode uses a deeper shade so a
    // 2 pt line reads on the pale background.
    static let peach    = dynamic(light: 0xE07A3A, dark: 0xF5A877, contrastLight: 0xA8500F, contrastDark: 0xFFD2B3)
    static let coral    = dynamic(light: 0xD85A70, dark: 0xF2899A, contrastLight: 0xA02A42, contrastDark: 0xFFC2CC)
    static let apricot  = dynamic(light: 0xD98E3A, dark: 0xF2C07E, contrastLight: 0x9A5C10, contrastDark: 0xFFE0B8)
    static let rose     = dynamic(light: 0xCF5872, dark: 0xEE8FA5, contrastLight: 0x9C2440, contrastDark: 0xFFC0CF)
    static let lavender = dynamic(light: 0x7A64C8, dark: 0xB3A2F0, contrastLight: 0x4F38A8, contrastDark: 0xDAD0FF)
    static let mint     = dynamic(light: 0x2E9C7A, dark: 0x82D4B5, contrastLight: 0x146E52, contrastDark: 0xBDEFDA)
    static let sky      = dynamic(light: 0x3A84CC, dark: 0x8BC1F2, contrastLight: 0x18599A, contrastDark: 0xC5E1FF)

    /// The selected segment of the speed bar and other "chosen" fills: a calm blue, deep
    /// enough in both modes for white text (system prominent buttons draw white on it).
    static let accent   = dynamic(light: 0x3B78D8, dark: 0x3F72CF, contrastLight: 0x1F55B0, contrastDark: 0x2F5FC0)
    /// Button and link text tinted with the accent hue (lighter than `accent` in dark mode).
    static let link     = dynamic(light: 0x2D68C4, dark: 0x9DC3F5, contrastLight: 0x1A4A9A, contrastDark: 0xCFE2FF)
    /// Text on `accent`.
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0xFFFFFF)
    /// 0.7.7 (FR-A12): Boost on, gold as in the original app (which used system yellow).
    static let gold = dynamic(light: 0xE8A317, dark: 0xF5C542)
    /// Text on gold: dark, so it reads on the bright yellow in both appearances.
    static let onGold = dynamic(light: 0x3A2A00, dark: 0x2B2000)

    /// Card surface: neutral grey with the faintest cool cast.
    static let surface  = dynamic(light: 0xF7F4EC, dark: 0x2A2B31, contrastLight: 0xFFFFFF, contrastDark: 0x1A1A1A)
    static let hairline = dynamic(light: 0x000000, dark: 0xFFFFFF, contrastLight: 0x000000, contrastDark: 0xFFFFFF)
    static let grid     = dynamic(light: 0x6E695E, dark: 0xC3C6CF, contrastLight: 0x000000, contrastDark: 0xFFFFFF)
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

// MARK: - Background

/// The backdrop of a window: a near-neutral, almost flat gradient with a faint cool cast. It is
/// static (drawn once, never animated) and the same colour runs under the title bar, so the
/// window reads as one surface. Plain window colour under Increase Contrast.
struct PastelBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if contrast == .increased {
            Color(nsColor: .windowBackgroundColor)
        } else {
            let colors = scheme == .dark
                ? [Color(hex: 0x1E1F24), Color(hex: 0x1B1C21)]
                : [Color(hex: 0xEAE6DC), Color(hex: 0xE2DDD1)]
            LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
        }
    }
}

extension View {
    /// The window backdrop behind the content, also drawn over the title bar strip so content
    /// that scrolls up disappears under a title bar of the same colour (the title bar itself
    /// is transparent). A short fade below the strip softens the cut. Use on the view that
    /// fills the window's content area; `fade` is the height of that fade.
    func pastelWindowBackground(fade: CGFloat = 12) -> some View {
        modifier(PastelWindowBackground(fade: fade))
    }
}

private struct PastelWindowBackground: ViewModifier {
    let fade: CGFloat
    @State private var titlebarHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectHidden(true, for: .top)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { titlebarHeight = $0 }
            .background { PastelBackground().ignoresSafeArea() }
            .overlay {
                if titlebarHeight > 0 {
                    PastelBackground()
                        .mask(alignment: .top) {
                            VStack(spacing: 0) {
                                Rectangle().frame(height: titlebarHeight)
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: fade)
                            }
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

// MARK: - Card surface

/// The surface of a content card: neutral and translucent, with a faint top wash of the card's
/// hue and a hairline edge. Opaque with a firm edge under Increase Contrast.
struct PastelCardBackground: View {
    let tint: Color
    var cornerRadius: CGFloat = 20
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if contrast == .increased {
            shape.fill(Pastel.surface)
                .overlay(shape.strokeBorder(Pastel.hairline.opacity(0.6), lineWidth: 1))
        } else {
            shape.fill(Pastel.surface.opacity(scheme == .dark ? 0.72 : 0.92))
                .overlay(shape.fill(LinearGradient(colors: [tint.opacity(scheme == .dark ? 0.045 : 0.035), .clear],
                                                   startPoint: .top, endPoint: .center)))
                .overlay(shape.strokeBorder(Pastel.hairline.opacity(0.07), lineWidth: 1))
        }
    }
}
