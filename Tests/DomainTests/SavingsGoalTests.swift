import Foundation
import Testing

@testable import FinanceTracker

/// Sparziele lassen sich nicht mehr setzen; gespeicherte bleiben erhalten.
@Suite("SavingsGoal")
struct SavingsGoalTests {
    @Test("Bearbeiten behält ein früher gesetztes Sparziel")
    func formEditKeepsStoredGoal() {
        let stored = Budget(name: "Urlaub", amount: 200, rolloverPolicy: .accumulate, targetAmount: 1000, targetDate: .distantFuture)
        let edited = BudgetFormEdit(
            name: "Urlaub 2027",
            systemIconName: "airplane",
            amount: 250,
            categoryIDs: [UUID()],
            rolloverAccumulate: true,
            periodPolicy: .calendarMonth(startDay: 1)
        ).applied(to: stored, baseCurrency: .eur)
        #expect(edited.amount == 250)
        #expect(edited.targetAmount == 1000)
        #expect(edited.targetDate == .distantFuture)
    }
}
