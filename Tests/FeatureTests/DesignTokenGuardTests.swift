import Foundation
import Testing

/// Schriftgrößen und Farben kommen in Features aus den Design-Tokens
/// (`AppTypography`, `AppPalette`), damit das Erscheinungsbild an einer
/// Stelle definiert ist. Berechnete Größen (z. B. Initialen im Bank-Logo)
/// sind erlaubt, feste Zahlen und eigene Farbwerte nicht.
@Suite("DesignTokenGuard")
struct DesignTokenGuardTests {
    private static func violations(matching pattern: String) throws -> [String] {
        try sourceLines(in: "FinanceTracker/Features", matching: pattern)
    }

    @Test("Keine festen Schriftgrößen in Features")
    func noFixedFontSizes() throws {
        let hits = try Self.violations(matching: #"\.font\(\.system\(size:\s*[0-9]"#)
        #expect(hits.isEmpty, "Feste Schriftgröße statt AppTypography: \(hits.joined(separator: ", "))")
    }

    @Test("Keine eigenen Farbwerte in Features")
    func noRawColors() throws {
        let hits = try Self.violations(matching: #"Color\((red|hex|white):|Color\(\.sRGB"#)
        #expect(hits.isEmpty, "Eigene Farbe statt AppPalette: \(hits.joined(separator: ", "))")
    }

    @Test("Ein Ladezeichen für alle: loadingLine und pullToRefresh")
    func noSystemSpinners() throws {
        let hits = try Self.violations(matching: #"ProgressView\((?!value:)|\.symbolEffect\(\.rotate"#)
        #expect(hits.isEmpty, "System-Kreisel statt loadingLine: \(hits.joined(separator: ", "))")
        // Auch der Mac zeigt bei `refreshable` seit macOS 27 den Kreisel.
        let pulls = try Self.violations(matching: #"(^|\s|\.)refreshable\s*\{"#)
        #expect(pulls.isEmpty, "refreshable statt pullToRefresh: \(pulls.joined(separator: ", "))")
    }
}
