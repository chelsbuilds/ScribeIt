import AppKit
import SwiftUI

/// Design tokens from the Native Style Foundry system (neutral graphite / porcelain palette),
/// converted from OKLCH. Light and dark are resolved automatically from the system appearance.
enum Theme {
    private static func dynamic(light: UInt32, dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
        func ns(_ hex: UInt32, _ a: CGFloat) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: a)
        }
        return Color(nsColor: NSColor(name: nil) { ap in
            ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark, darkAlpha) : ns(light, 1)
        })
    }
    static let background = dynamic(light: 0xFFFFFF, dark: 0x0D0E11)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x16171A)
    static let foreground = dynamic(light: 0x090B0F, dark: 0xECEFF2)
    static let primary = dynamic(light: 0x1C1F24, dark: 0xE3E5E7)
    static let primaryForeground = dynamic(light: 0xFFFFFF, dark: 0x101214)
    static let secondary = dynamic(light: 0xEEF0F4, dark: 0x252729)
    static let mutedForeground = dynamic(light: 0x6C727B, dark: 0x9B9FA5)
    static let border = dynamic(light: 0xE3E5E8, dark: 0xFFFFFF, darkAlpha: 0.10)
    static let destructive = dynamic(light: 0xD01D21, dark: 0xF3625D)

    // Shape (4 px rhythm; inner radius is never rounder than its parent)
    static let cardRadius: CGFloat = 22
    static let controlRadius: CGFloat = 14
    static let space: CGFloat = 4
}

/// Pressed controls shrink to ~95% and spring back.
struct PressableStyle: ButtonStyle {
    enum Kind { case primary, secondary, destructive }
    var kind: Kind = .secondary

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color = kind == .primary ? Theme.primaryForeground : (kind == .destructive ? Theme.destructive : Theme.foreground)
        let bg: Color = kind == .primary ? Theme.primary : Theme.secondary
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(bg))
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}
