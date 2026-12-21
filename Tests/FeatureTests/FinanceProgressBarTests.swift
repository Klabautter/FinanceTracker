import Testing

@testable import FinanceTracker

/// Die Tempo-Markierung im Budgetbalken (erwarteter Stand heute) erscheint
/// nur, wo sie etwas aussagt (Entscheid 08.12.2026).
@MainActor
@Suite("FinanceProgressBar: Tempo-Markierung")
struct FinanceProgressBarTests {
    @Test("Sichtbar zwischen leerem und vollem Balken")
    func visibleWhilePartlyUsed() {
        #expect(FinanceProgressBar.visibleMarker(fraction: 0.34, marker: 0.26) == 0.26)
        #expect(FinanceProgressBar.visibleMarker(fraction: 0.1, marker: 0.5) == 0.5)
    }

    @Test("Ausgeblendet bei leerem, negativem oder überschrittenem Budget")
    func hiddenWhenMeaningless() {
        #expect(FinanceProgressBar.visibleMarker(fraction: 0, marker: 0.26) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: -0.08, marker: 0.26) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: 1, marker: 0.26) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: 1.4, marker: 0.26) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: .nan, marker: 0.26) == nil)
    }

    @Test("Ohne sinnvolle Markierung nichts zeigen")
    func hiddenWithoutMarker() {
        #expect(FinanceProgressBar.visibleMarker(fraction: 0.4, marker: nil) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: 0.4, marker: 0) == nil)
        #expect(FinanceProgressBar.visibleMarker(fraction: 0.4, marker: 1) == nil)
    }
}
