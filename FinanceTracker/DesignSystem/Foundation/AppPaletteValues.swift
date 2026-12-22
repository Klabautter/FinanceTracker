import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// Gehört zur App und zur Widget-Erweiterung.

/// Die Hex-Werte der Palette, getrennt von den SwiftUI-Farben, damit ein
/// Test den Kontrast nachrechnen kann (`PaletteContrastTests`). Farben, die
/// als Text stehen (Beträge, Hinweise), halten auf jeder Fläche WCAG AA
/// (4,5 : 1), Diagrammlinien 3 : 1 auf Karte und Arbeitsfläche.
enum AppPaletteValues {
    struct Pair: Sendable, Equatable {
        let light: UInt32
        let dark: UInt32
    }

    static let canvas = Pair(light: 0xF4F4F6, dark: 0x161618)
    static let card = Pair(light: 0xFFFFFF, dark: 0x212124)
    static let sunken = Pair(light: 0xEEEEF1, dark: 0x2A2A2D)
    static let raised = Pair(light: 0xF7F7F9, dark: 0x28282B)

    // Ein Satz für Mac, iPhone und Widget. Als Text halten sie AA auf den
    // Flächen beider Geräte (`PaletteContrastTests`).
    static let accent = Pair(light: 0x2F68C4, dark: 0x7FB0FF)
    static let positive = Pair(light: 0x1F7A4A, dark: 0x4FCF8B)
    static let critical = Pair(light: 0xC03A3C, dark: 0xFF8A82)
    static let warning = Pair(light: 0x935A0C, dark: 0xF2B04D)
    static let chartIncome = Pair(light: 0x57B584, dark: 0x64C793)
    static let chartExpense = Pair(light: 0xE77B7C, dark: 0xF08B8C)
    static let chartForecast = Pair(light: 0x85858F, dark: 0x76767E)

    /// iPhone-Flächen: Seite, angehobene Kleinfläche, Sheet.
    static let calmSurfaces: [(name: String, value: Pair)] = [
        ("page", Pair(light: 0xFFFFFF, dark: 0x000000)),
        ("raised", Pair(light: 0xF2F2F7, dark: 0x1C1C1E)),
        ("sheet", Pair(light: 0xFFFFFF, dark: 0x2C2C2E))
    ]
    /// Mac-Flächen, auf denen Text in einer Signalfarbe stehen kann.
    static let surfaces: [(name: String, value: Pair)] = [
        ("canvas", canvas), ("card", card), ("sunken", sunken), ("raised", raised)
    ]
    /// Farben, die als Text verwendet werden.
    static let textColors: [(name: String, value: Pair)] = [
        ("accent", accent), ("positive", positive), ("critical", critical), ("warning", warning)
    ]

    /// Deckkraft einer adaptiven Farbe für Erscheinungsbild und „Kontrast
    /// erhöhen“; macOS und iOS wählen sie identisch. Ohne eigenen
    /// Hochkontrast-Wert gilt die normale Deckkraft.
    static func alpha(
        isDark: Bool, isHighContrast: Bool,
        light: Double, dark: Double,
        highContrastLight: Double?, highContrastDark: Double?
    ) -> Double {
        if isDark {
            return isHighContrast ? highContrastDark ?? dark : dark
        }
        return isHighContrast ? highContrastLight ?? light : light
    }

    /// Kontrastverhältnis zweier sRGB-Farben nach WCAG 2.1 (1 … 21).
    static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            func channel(_ value: UInt32) -> Double {
                let scaled = Double(value) / 255
                return scaled <= 0.04045 ? scaled / 12.92 : pow((scaled + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel((hex >> 16) & 0xFF) + 0.7152 * channel((hex >> 8) & 0xFF) + 0.0722 * channel(hex & 0xFF)
        }
        let lighter = max(luminance(first), luminance(second))
        let darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }
}

extension Color {
    init(_ pair: AppPaletteValues.Pair) {
        self.init(light: pair.light, dark: pair.dark)
    }

    /// Adaptive Farbe aus zwei Hex-Werten.
    /// `highContrast…Alpha`: Deckkraft bei „Kontrast erhöhen" (Bedienungs-
    /// hilfen); ohne Angabe wie im normalen Modus.
    init(
        light: UInt32, lightAlpha: Double = 1, dark: UInt32, darkAlpha: Double = 1,
        highContrastLightAlpha: Double? = nil, highContrastDarkAlpha: Double? = nil
    ) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .vibrantDark,
                .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark
            ])
            let isDark = [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains(match)
            let isHighContrast = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark].contains(match)
            let alpha = AppPaletteValues.alpha(
                isDark: isDark, isHighContrast: isHighContrast,
                light: lightAlpha, dark: darkAlpha,
                highContrastLight: highContrastLightAlpha, highContrastDark: highContrastDarkAlpha
            )
            return NSColor(hex: isDark ? dark : light, alpha: alpha)
        })
        #elseif os(iOS)
        self.init(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            // Wie auf dem Mac: „Kontrast erhöhen" macht Haarlinien kräftiger.
            let isHighContrast = traits.accessibilityContrast == .high
            let alpha = AppPaletteValues.alpha(
                isDark: isDark, isHighContrast: isHighContrast,
                light: lightAlpha, dark: darkAlpha,
                highContrastLight: highContrastLightAlpha, highContrastDark: highContrastDarkAlpha
            )
            return UIColor(hex: isDark ? dark : light, alpha: alpha)
        })
        #else
        self.init(.sRGB, red: Double((light >> 16) & 0xFF) / 255, green: Double((light >> 8) & 0xFF) / 255, blue: Double(light & 0xFF) / 255, opacity: lightAlpha)
        #endif
    }
}

#if os(macOS)
private extension NSColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#elseif os(iOS)
private extension UIColor {
    convenience init(hex: UInt32, alpha: Double) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
#endif
