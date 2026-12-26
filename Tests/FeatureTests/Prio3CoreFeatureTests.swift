import Foundation
import Testing
@testable import FinanceTracker

@MainActor
@Suite("Prio3 core feature consistency")
struct Prio3CoreFeatureTests {
    @Test("Category shares handle zero totals and round decimal percentages")
    func categoryShares() {
        #expect(SpendingShare.fraction(25, total: 100) == 0.25)
        #expect(SpendingShare.fraction(10, total: 0) == 0)
        #expect(SpendingShare.percent(1, total: 6) == 17)
        #expect(SpendingShare.percent(1, total: -1) == 0)
    }
}
