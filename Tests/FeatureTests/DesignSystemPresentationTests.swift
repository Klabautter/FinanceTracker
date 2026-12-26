import Testing

@testable import FinanceTracker

@Suite("Design-System-Präsentationsrollen")
struct DesignSystemPresentationTests {
    @Test("Jede semantische Rolle hat ein eindeutiges Symbol und einen Accessibility-Präfix")
    func semanticToneMetadataIsComplete() {
        let symbols = Set(AppTone.allCases.map(\.defaultSystemImage))
        let prefixes = Set(AppTone.allCases.map(\.accessibilityPrefix))

        #expect(symbols.count == AppTone.allCases.count)
        #expect(prefixes.count == AppTone.allCases.count)
        #expect(AppTone.positive.accessibilityPrefix == "Erfolgreich")
        #expect(AppTone.warning.accessibilityPrefix == "Warnung")
        #expect(AppTone.critical.accessibilityPrefix == "Fehler")
        #expect(AppTone.information.accessibilityPrefix == "Information")
    }
}
