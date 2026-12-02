import Foundation
import Testing
@testable import FinanceTracker

@Suite("Händler-Kategorie")
struct MerchantCategoryTests {
    @Test("Kategorie mit dem höchsten Betrag färbt den Händler")
    func dominantCategoryWins() {
        let food = UUID()
        let household = UUID()
        let totals: [UUID?: Decimal] = [food: 120, household: 30, nil: 80]
        #expect(AnalyticsCalculator.dominantCategory(totals) == food)
    }

    @Test("Überwiegend unkategorisiert bleibt ohne Farbe")
    func uncategorizedDominates() {
        let food = UUID()
        let totals: [UUID?: Decimal] = [food: 10, nil: 90]
        #expect(AnalyticsCalculator.dominantCategory(totals) == nil)
        #expect(AnalyticsCalculator.dominantCategory([:]) == nil)
    }

    @Test("Gleichstand ist stabil")
    func tieIsDeterministic() {
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let totals: [UUID?: Decimal] = [a: 50, b: 50]
        #expect(AnalyticsCalculator.dominantCategory(totals) == a)
    }
}
