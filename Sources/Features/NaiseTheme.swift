import SwiftUI

/// Appearance choice shown in Settings > Appearance (persisted with @AppStorage).
enum NaiseAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "naiseAppearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System Default"
        case .light: return "Light Mode"
        case .dark: return "Dark Mode"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    /// nil means "follow the system".
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Central adaptive design tokens for Naise+ (monochrome only).
/// Light = Silver Liquid Glass, Dark = Graphite Liquid Glass.
/// Values come from the approved V1.0 interactive preview.
struct NaiseTheme {
    let isDark: Bool

    private static func hex(_ value: UInt32, opacity: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: opacity
        )
    }

    // Text
    var ink: Color { isDark ? Self.hex(0xF2F3F5) : Self.hex(0x0A0A0B) }
    var secondary: Color { isDark ? Color.white.opacity(0.72) : Color.black.opacity(0.66) }

    // Background
    var backgroundTop: Color { isDark ? Self.hex(0x1A1B1E) : Self.hex(0xF3F4F6) }
    var backgroundBottom: Color { isDark ? Self.hex(0x070708) : Self.hex(0xC6CAD1) }
    var backgroundSheen: Color { Color.white.opacity(isDark ? 0.06 : 0.55) }

    // Brushed-metal accents (primary buttons)
    var metalLight: Color { isDark ? Self.hex(0xF4F5F7) : Self.hex(0x55575C) }
    var metalMid: Color { isDark ? Self.hex(0xC4C7CC) : Self.hex(0x1B1C1F) }
    var metalDeep: Color { isDark ? Self.hex(0x8E9298) : Self.hex(0x0C0C0E) }
    var accent: Color { isDark ? Self.hex(0xD8DADE) : Self.hex(0x2A2B2E) }
    /// Text/icon color placed on top of a metal fill.
    var onMetal: Color { isDark ? Self.hex(0x0A0A0B) : Color.white }

    /// Top-to-bottom, like the preview's metal buttons.
    var metalGradient: LinearGradient {
        LinearGradient(
            colors: [metalLight, metalMid, metalDeep],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // Selected state (segmented control, badges)
    var selFill: Color { isDark ? Self.hex(0xD8DADE) : Self.hex(0x2A2B2E) }
    var selText: Color { isDark ? Self.hex(0x0A0A0B) : Color.white }

    var inactiveFill: Color { isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06) }

    // Glass cards
    var cardFill: Color { isDark ? Self.hex(0x1E1F22, opacity: 0.62) : Color.white.opacity(0.55) }
    var cardFillStrong: Color { isDark ? Self.hex(0x2A2B2F, opacity: 0.75) : Color.white.opacity(0.75) }
    var cardStrokeTop: Color { Color.white.opacity(isDark ? 0.28 : 0.95) }
    var cardStrokeBottom: Color { Color.white.opacity(isDark ? 0.06 : 0.35) }
    var highlight: Color { Color.white.opacity(isDark ? 0.14 : 0.9) }
    var cardShadow: Color { Color.black.opacity(isDark ? 0.55 : 0.12) }

    // Play badge (Home header)
    var playTop: Color { isDark ? Self.hex(0x3B3C40) : Self.hex(0xD6D9DE) }
    var playBottom: Color { isDark ? Self.hex(0x202124) : Self.hex(0xA2A6AD) }
    var playGlyph: Color { isDark ? Self.hex(0xE9EAEC) : Color.white }
}

/// Flat monochrome switch matching the preview (52 x 30).
struct NaiseToggleStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let theme = NaiseTheme(isDark: scheme == .dark)
        return Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? theme.selFill : theme.cardFillStrong)
                    .overlay { Capsule().strokeBorder(theme.cardStrokeTop, lineWidth: 1) }
                Circle()
                    .fill(configuration.isOn ? theme.selText : theme.secondary)
                    .frame(width: 24, height: 24)
                    .padding(3)
            }
            .frame(width: 52, height: 30)
            .animation(.easeInOut(duration: 0.2), value: configuration.isOn)
        }
        .buttonStyle(.plain)
    }
}
