import AppKit
import SwiftUI

// The look of GOS SFX Library and its server (Sources/App/Theme.swift there): the CableTron Dark and Light
// palettes from GOS Crew Planner, amber accent, GOS logo in an amber-ruled header. Trimmed to what this app uses.

enum UIStyle: String, CaseIterable, Identifiable, Sendable {
    case dark, light
    var id: String { rawValue }
    var name: String { self == .dark ? "Dark" : "Light" }

    init(saved: String?) {
        switch saved {
        case "light", "crewLight": self = .light
        default: self = .dark
        }
    }
}

struct Palette {
    var isDark: Bool
    var background, panel, field, border, borderStrong: UInt32
    var text, textSecondary, textMuted: UInt32
    var amber, amberText, onAmber, selection, rowAlt: UInt32
    var meterBackground: UInt32
    var titleFont: CGFloat
    var logoHeight: CGFloat
    var buttonFont: CGFloat
    var buttonPadding: CGFloat
    var radius: CGFloat
    var headerRule: CGFloat

    static let dark = Palette(
        isDark: true,
        background: 0x333333, panel: 0x444444, field: 0x505050, border: 0x555555, borderStrong: 0x8A8A8A,
        text: 0xE0E0E0, textSecondary: 0xBBBBBB, textMuted: 0xA6A6A6,
        amber: 0xF2A848, amberText: 0xF2A848, onAmber: 0x1A1A1A, selection: 0x4A4136, rowAlt: 0x383838,
        meterBackground: 0x2A2A2A,
        titleFont: 21, logoHeight: 42, buttonFont: 12.5, buttonPadding: 10, radius: 6, headerRule: 2)

    static let light = Palette(
        isDark: false,
        background: 0xFFFFFF, panel: 0xD8D8D8, field: 0xFFFFFF, border: 0xC0C0C0, borderStrong: 0x8F8F8F,
        text: 0x1A1A1A, textSecondary: 0x444444, textMuted: 0x616161,
        amber: 0xF2A848, amberText: 0x7D560F, onAmber: 0x1A1A1A, selection: 0xF2EEE7, rowAlt: 0xF4F4F4,
        meterBackground: 0xF4F4F4,
        titleFont: 21, logoHeight: 42, buttonFont: 12.5, buttonPadding: 10, radius: 6, headerRule: 2)
}

@MainActor
enum Theme {
    static var style = UIStyle(saved: UserDefaults.standard.string(forKey: "uiStyle"))
    static var p: Palette { style == .dark ? .dark : .light }

    static var isDark: Bool { p.isDark }
    static var colorScheme: ColorScheme { p.isDark ? .dark : .light }
    static var appearance: NSAppearance? { NSAppearance(named: p.isDark ? .darkAqua : .aqua) }

    static var background: Color { Color(hex: p.background) }
    static var panel: Color { Color(hex: p.panel) }
    static var field: Color { Color(hex: p.field) }
    static var border: Color { Color(hex: p.border) }
    static var text: Color { Color(hex: p.text) }
    static var textSecondary: Color { Color(hex: p.textSecondary) }
    static var textMuted: Color { Color(hex: p.textMuted) }
    static var amber: Color { Color(hex: p.amber) }
    static var amberText: Color { Color(hex: p.amberText) }
    static var onAmber: Color { Color(hex: p.onAmber) }
    static var selection: Color { Color(hex: p.selection) }
    static var meterBackground: Color { Color(hex: p.meterBackground) }
    /// Bright status-LED green.
    static var ledGreen: Color { Color(hex: 0x2BE02B) }
    /// Alarm red.
    static var danger: Color { Color(hex: p.isDark ? 0xF05252 : 0xC62828) }
    static var nsBackground: NSColor { NSColor(hex: p.background) }
}

/// Gareth Owen Sound logo (chrome artwork, transparent background).
struct GOSLogo: View {
    static let image: NSImage? = Bundle.main.url(forResource: "gos-logo", withExtension: "png").flatMap(NSImage.init(contentsOf:))

    var body: some View {
        if let img = GOSLogo.image {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .shadow(color: .black.opacity(Theme.isDark ? 0 : 0.85), radius: 0.6, x: 0, y: 0)
                .shadow(color: .black.opacity(Theme.isDark ? 0 : 0.35), radius: 1.5, x: 0, y: 0.5)
                .help("Gareth Owen Sound")
        } else {
            Text("GOS").font(.system(size: 20, weight: .heavy, design: .rounded)).foregroundStyle(Theme.textSecondary)
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// Console button. `prominent` = amber fill; `active` = lit amber outline.
struct ConsoleButtonStyle: ButtonStyle {
    var prominent = false
    var active = false
    var height: CGFloat = 28
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let r = Theme.p.radius
        configuration.label
            .font(.system(size: Theme.p.buttonFont, weight: prominent ? .semibold : .regular))
            .padding(.horizontal, Theme.p.buttonPadding)
            .frame(minHeight: height)
            .foregroundStyle(prominent ? Theme.onAmber : (active ? Theme.amberText : Theme.text))
            .background(RoundedRectangle(cornerRadius: r).fill(prominent ? Theme.amber : (active ? Theme.selection : Theme.field)))
            .overlay(RoundedRectangle(cornerRadius: r)
                .stroke(prominent ? Color(hex: Theme.p.amberText) : (active ? Theme.amber : Theme.border), lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .contentShape(Rectangle())
    }
}

/// A status light like the ones in the SFX Library header.
struct StatusLED: View {
    let colour: Color
    var glow = true
    var size: CGFloat = 10
    var body: some View {
        Circle().fill(colour).frame(width: size, height: size)
            .shadow(color: colour.opacity(glow ? 0.7 : 0), radius: glow ? 4 : 0)
    }
}
