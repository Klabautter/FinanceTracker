import SwiftUI

/// Kategoriefarben: klar unterscheidbar für Symbole und Diagramme, auf
/// hellem und dunklem Grund abgestimmt.
extension CategoryColorToken {
    var color: Color {
        switch self {
        case .blue: Color(light: 0x2F7CF6, dark: 0x5B9BFF)
        case .green: Color(light: 0x22A35A, dark: 0x3FD17F)
        case .orange: Color(light: 0xF08A24, dark: 0xFFA24D)
        case .purple: Color(light: 0x9B5DE5, dark: 0xB887FF)
        case .red: Color(light: 0xE5484D, dark: 0xFF6B6B)
        case .teal: Color(light: 0x14A3A3, dark: 0x3CCFCF)
        case .yellow: Color(light: 0xD4A017, dark: 0xF5C542)
        case .indigo: Color(light: 0x5E5CE6, dark: 0x8583FF)
        case .gray: Color(light: 0x8A8A93, dark: 0x9E9EA6)
        }
    }

    /// Pastellvariante (kräftig genug, um Kategorien auf einen Blick zu
    /// erkennen) für ruhige Flächen (Anteilsbalken, Punkte, Budgets):
    /// dieselbe Farbfamilie wie `color`, aber Rot liest sich nicht als
    /// Warnung. Eine Kategorie trägt überall ihre eigene Farbe; es wird nie
    /// auf einen anderen Ton ausgewichen, auch wenn zwei Kategorien dieselbe
    /// Farbe haben.
    var pastel: Color {
        switch self {
        case .blue: Color(light: 0x5E9BF2, dark: 0x6FA5F5)
        case .green: Color(light: 0x4DBB80, dark: 0x5FCB8E)
        case .orange: Color(light: 0xF0935A, dark: 0xF59B5E)
        case .purple: Color(light: 0xA97FE8, dark: 0xB08CF2)
        case .red: Color(light: 0xEA7391, dark: 0xF0809A)
        case .teal: Color(light: 0x3FB5B5, dark: 0x52C7C7)
        case .yellow: Color(light: 0xDDAF3C, dark: 0xE8BE4E)
        case .indigo: Color(light: 0x7D7FEB, dark: 0x8E90F5)
        case .gray: Color(light: 0xA5A5AE, dark: 0x9A9AA2)
        }
    }

    /// Flächenfarbe einer Kategorie; ohne Kategorie („Ohne Kategorie“,
    /// „Rest“) grau.
    static func areaColor(for category: Category?) -> Color {
        areaToken(for: category).pastel
    }

    /// Farbton hinter `areaColor`: immer der eigene der Kategorie.
    static func areaToken(for category: Category?) -> CategoryColorToken {
        category?.colorToken ?? .gray
    }

    var localizedName: String {
        switch self {
        case .blue: String(localized: "Blau")
        case .green: String(localized: "Grün")
        case .orange: String(localized: "Orange")
        case .purple: String(localized: "Violett")
        case .red: String(localized: "Rot")
        case .teal: String(localized: "Türkis")
        case .yellow: String(localized: "Gelb")
        case .indigo: String(localized: "Indigo")
        case .gray: String(localized: "Grau")
        }
    }
}
