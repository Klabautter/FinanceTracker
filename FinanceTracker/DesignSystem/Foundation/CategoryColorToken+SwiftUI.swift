import SwiftUI

/// Der eine Farbsatz für Kategorien, Tags und Konten, auf Mac, iPhone und im
/// Widget: weiche Töne, kräftig genug zum Wiedererkennen; Rot liest sich
/// nicht als Warnung. Nur für Symbole, Punkte und Flächen, nie für Text.
/// Gehört zur App und zur Widget-Erweiterung.
extension CategoryColorToken {
    var values: AppPaletteValues.Pair {
        switch self {
        case .blue: .init(light: 0x5E9BF2, dark: 0x6FA5F5)
        case .green: .init(light: 0x4DBB80, dark: 0x5FCB8E)
        case .orange: .init(light: 0xF0935A, dark: 0xF59B5E)
        case .purple: .init(light: 0xA97FE8, dark: 0xB08CF2)
        case .red: .init(light: 0xEA7391, dark: 0xF0809A)
        case .teal: .init(light: 0x3FB5B5, dark: 0x52C7C7)
        case .yellow: .init(light: 0xDDAF3C, dark: 0xE8BE4E)
        case .indigo: .init(light: 0x7D7FEB, dark: 0x8E90F5)
        case .gray: .init(light: 0xA5A5AE, dark: 0x9A9AA2)
        }
    }

    var color: Color { Color(values) }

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
