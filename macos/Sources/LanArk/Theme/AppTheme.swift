import SwiftUI

enum AppTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case sepia = "sepia"
    case sage = "sage"
    case warmDark = "warmDark"
    case midnight = "midnight"
    case system = "system"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sepia: return "暖纸护眼"
        case .sage: return "豆沙柔绿"
        case .warmDark: return "暖夜低蓝光"
        case .midnight: return "柔暗夜读"
        case .system: return "跟随系统"
        }
    }

    var subtitle: String {
        switch self {
        case .sepia: return "米黄纸质底色，长时间浏览不刺眼"
        case .sage: return "低饱和豆沙绿，缓解视觉疲劳"
        case .warmDark: return "暖炭暗色低蓝光，适合夜间阅读"
        case .midnight: return "柔和深灰蓝底，避免纯黑高反差"
        case .system: return "自动适配 macOS 浅色与深色模式"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .sepia, .sage: return .light
        case .warmDark, .midnight: return .dark
        case .system: return nil
        }
    }

    var palette: ThemePalette {
        switch self {
        case .sepia:
            return ThemePalette(
                background: Color(hex: 0xF3EDE0),
                surface: Color(hex: 0xFAF6EC),
                surfaceElevated: Color(hex: 0xEFE7D6),
                border: Color(hex: 0xDDD3BE),
                primaryText: Color(hex: 0x382F25),
                secondaryText: Color(hex: 0x736657),
                accent: Color(hex: 0xA65E2E),
                readerBackground: Color(hex: 0xEAE2D2),
                previewSwatches: [Color(hex: 0xF3EDE0), Color(hex: 0xFAF6EC), Color(hex: 0xA65E2E)]
            )
        case .sage:
            return ThemePalette(
                background: Color(hex: 0xE6EFE8),
                surface: Color(hex: 0xF2F7F3),
                surfaceElevated: Color(hex: 0xDCE8DF),
                border: Color(hex: 0xC6D7CA),
                primaryText: Color(hex: 0x223228),
                secondaryText: Color(hex: 0x566D5E),
                accent: Color(hex: 0x3B7A57),
                readerBackground: Color(hex: 0xDCE6DF),
                previewSwatches: [Color(hex: 0xE6EFE8), Color(hex: 0xF2F7F3), Color(hex: 0x3B7A57)]
            )
        case .warmDark:
            return ThemePalette(
                background: Color(hex: 0x1D1A17),
                surface: Color(hex: 0x27231F),
                surfaceElevated: Color(hex: 0x322C27),
                border: Color(hex: 0x3F3830),
                primaryText: Color(hex: 0xE4DCD1),
                secondaryText: Color(hex: 0xA69B8D),
                accent: Color(hex: 0xD49252),
                readerBackground: Color(hex: 0x161411),
                previewSwatches: [Color(hex: 0x1D1A17), Color(hex: 0x27231F), Color(hex: 0xD49252)]
            )
        case .midnight:
            return ThemePalette(
                background: Color(hex: 0x181C22),
                surface: Color(hex: 0x21262E),
                surfaceElevated: Color(hex: 0x2A313C),
                border: Color(hex: 0x353E4B),
                primaryText: Color(hex: 0xDCE2EB),
                secondaryText: Color(hex: 0x93A0B2),
                accent: Color(hex: 0x6BA3D6),
                readerBackground: Color(hex: 0x12151A),
                previewSwatches: [Color(hex: 0x181C22), Color(hex: 0x21262E), Color(hex: 0x6BA3D6)]
            )
        case .system:
            return ThemePalette(
                background: Color(nsColor: .windowBackgroundColor),
                surface: Color(nsColor: .controlBackgroundColor),
                surfaceElevated: Color(nsColor: .underPageBackgroundColor),
                border: Color.secondary.opacity(0.18),
                primaryText: Color.primary,
                secondaryText: Color.secondary,
                accent: Color.accentColor,
                readerBackground: Color(nsColor: .windowBackgroundColor),
                previewSwatches: [Color(nsColor: .windowBackgroundColor), Color(nsColor: .controlBackgroundColor), Color.accentColor]
            )
        }
    }
}

struct ThemePalette: Sendable {
    let background: Color
    let surface: Color
    let surfaceElevated: Color
    let border: Color
    let primaryText: Color
    let secondaryText: Color
    let accent: Color
    let readerBackground: Color
    let previewSwatches: [Color]
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

private struct ThemePaletteKey: EnvironmentKey {
    static let defaultValue: ThemePalette = AppTheme.sepia.palette
}

extension EnvironmentValues {
    var themePalette: ThemePalette {
        get { self[ThemePaletteKey.self] }
        set { self[ThemePaletteKey.self] = newValue }
    }
}
