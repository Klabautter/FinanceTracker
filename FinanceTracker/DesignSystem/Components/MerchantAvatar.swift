import SwiftUI

/// Bekannte Händler mit Markenfarbe und Monogramm.
///
/// Reine Darstellung, lokal und ohne Netzwerkabruf: keine Logos, nur Farbe
/// und Kürzel, damit häufige Händler in Listen sofort wiedererkennbar sind.
struct MerchantBrand: Equatable, Sendable {
    let monogram: String
    let background: UInt32
    let foreground: UInt32

    /// Schlüssel sind kleingeschriebene, durch Leerzeichen getrennte Wörter;
    /// sie müssen als ganze Wörter im Händlernamen vorkommen („dm“ trifft
    /// „dm-drogerie markt“, aber nicht „Admiral“).
    private static let catalog: [(key: String, brand: MerchantBrand)] = [
        ("rewe", .init(monogram: "R", background: 0xCC071E, foreground: 0xFFFFFF)),
        ("billa", .init(monogram: "B", background: 0xFFE300, foreground: 0xD6001C)),
        ("spar", .init(monogram: "S", background: 0x007A3E, foreground: 0xFFFFFF)),
        ("hofer", .init(monogram: "H", background: 0x1C2F6B, foreground: 0xFFFFFF)),
        ("aldi", .init(monogram: "A", background: 0x00005F, foreground: 0xFFFFFF)),
        ("lidl", .init(monogram: "L", background: 0x0050AA, foreground: 0xFFF000)),
        ("edeka", .init(monogram: "E", background: 0xFFE500, foreground: 0x1A4392)),
        ("netto", .init(monogram: "N", background: 0xFFE600, foreground: 0xD7001A)),
        ("penny", .init(monogram: "P", background: 0xCD1414, foreground: 0xFFFFFF)),
        ("kaufland", .init(monogram: "K", background: 0xE10915, foreground: 0xFFFFFF)),
        ("dm", .init(monogram: "dm", background: 0x0A3C7D, foreground: 0xFFFFFF)),
        ("rossmann", .init(monogram: "R", background: 0xC3002F, foreground: 0xFFFFFF)),
        ("bipa", .init(monogram: "B", background: 0xE6007E, foreground: 0xFFFFFF)),
        ("amazon", .init(monogram: "a", background: 0x232F3E, foreground: 0xFF9900)),
        ("paypal", .init(monogram: "P", background: 0x003087, foreground: 0xFFFFFF)),
        ("uber", .init(monogram: "U", background: 0x000000, foreground: 0xFFFFFF)),
        ("bolt", .init(monogram: "B", background: 0x34D186, foreground: 0x000000)),
        ("starbucks", .init(monogram: "S", background: 0x006241, foreground: 0xFFFFFF)),
        ("mcdonalds", .init(monogram: "M", background: 0xDA291C, foreground: 0xFFC72C)),
        ("burger king", .init(monogram: "BK", background: 0xD62300, foreground: 0xFFFFFF)),
        ("lieferando", .init(monogram: "L", background: 0xFF8000, foreground: 0xFFFFFF)),
        ("mjam", .init(monogram: "M", background: 0xD70F64, foreground: 0xFFFFFF)),
        ("spotify", .init(monogram: "S", background: 0x1DB954, foreground: 0x000000)),
        ("netflix", .init(monogram: "N", background: 0x000000, foreground: 0xE50914)),
        ("apple", .init(monogram: "A", background: 0x1D1D1F, foreground: 0xFFFFFF)),
        ("google", .init(monogram: "G", background: 0x4285F4, foreground: 0xFFFFFF)),
        ("ikea", .init(monogram: "I", background: 0x0058A3, foreground: 0xFFDB00)),
        ("zalando", .init(monogram: "Z", background: 0xFF6900, foreground: 0xFFFFFF)),
        ("h&m", .init(monogram: "H&M", background: 0xE50010, foreground: 0xFFFFFF)),
        ("mediamarkt", .init(monogram: "MM", background: 0xDF0000, foreground: 0xFFFFFF)),
        ("media markt", .init(monogram: "MM", background: 0xDF0000, foreground: 0xFFFFFF)),
        ("saturn", .init(monogram: "S", background: 0xEF7C00, foreground: 0xFFFFFF)),
        ("shell", .init(monogram: "S", background: 0xFFD500, foreground: 0xDD1D21)),
        ("omv", .init(monogram: "OMV", background: 0x0A2D73, foreground: 0xFFFFFF)),
        ("aral", .init(monogram: "A", background: 0x0062B6, foreground: 0xFFFFFF)),
        ("wiener linien", .init(monogram: "WL", background: 0xE20613, foreground: 0xFFFFFF)),
        ("öbb", .init(monogram: "ÖBB", background: 0xE2002A, foreground: 0xFFFFFF)),
        ("deutsche bahn", .init(monogram: "DB", background: 0xEC0016, foreground: 0xFFFFFF)),
        ("flixbus", .init(monogram: "F", background: 0x73D700, foreground: 0xFFFFFF)),
        ("vodafone", .init(monogram: "V", background: 0xE60000, foreground: 0xFFFFFF)),
        ("telekom", .init(monogram: "T", background: 0xE20074, foreground: 0xFFFFFF)),
        ("magenta", .init(monogram: "M", background: 0xE20074, foreground: 0xFFFFFF)),
        ("a1", .init(monogram: "A1", background: 0xDA291C, foreground: 0xFFFFFF))
    ]

    /// Marke zu einem Händlernamen, sonst `nil`.
    static func match(_ merchantName: String) -> MerchantBrand? {
        let normalized = " " + words(of: merchantName).joined(separator: " ") + " "
        return catalog.first { normalized.contains(" \($0.key) ") }?.brand
    }

    /// Anfangsbuchstabe des ersten Wortes (Zeilen-Zeichen der iPhone-Listen).
    static func initial(of merchantName: String) -> String {
        guard let first = merchantName.first(where: { $0.isLetter || $0.isNumber }) else { return "?" }
        return String(first).uppercased()
    }

    private static func words(of name: String) -> [String] {
        name.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "&") })
            .map(String.init)
    }
}

/// Symbol einer Buchung: Marke als Monogramm, sonst das Kategorie-Symbol;
/// ohne Kategorie ein gestrichelter Ring mit Etikett: „noch einordnen“.
/// Kein Anfangsbuchstabe: „U“ für „Unbekannter Händler“ sähe aus wie Uber.
struct MerchantAvatar: View {
    let merchantName: String
    let categorySymbol: String?
    var categoryColor: Color?
    var size: CGFloat = 34

    var body: some View {
        Group {
            if let brand = MerchantBrand.match(merchantName) {
                monogram(brand.monogram, background: Color(hex: brand.background), foreground: Color(hex: brand.foreground))
            } else if let categorySymbol {
                IconTile(systemName: categorySymbol, color: categoryColor ?? .gray, size: size)
            } else {
                Image(systemName: "tag")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .overlay(
                        Circle().strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5]))
                    )
            }
        }
        .accessibilityHidden(true)
    }

    private func monogram(_ text: String, background: Color, foreground: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: size * (text.count > 2 ? 0.3 : 0.42), weight: .bold, design: .rounded))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 3)
            .frame(width: size, height: size)
            .background(Circle().fill(background))
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
