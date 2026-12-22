import Foundation
import Testing

@testable import FinanceTracker

/// Sparziele lassen sich nicht mehr setzen; gespeicherte bleiben erhalten.
@Suite("SavingsGoal")
struct SavingsGoalTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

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

    @Test("Persistenz-Roundtrip bewahrt Sparziel")
    func persistenceRoundtrip() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let targetDate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!
        let budget = Budget(
            name: "Urlaub",
            amount: 300,
            categoryIDs: [UUID()],
            rolloverPolicy: .accumulate,
            targetAmount: 1200,
            targetDate: targetDate
        )
        try await dependencies.budgetRepository.upsert([budget])
        let loaded = try #require(try await dependencies.budgetRepository.budget(id: budget.id))
        #expect(loaded.targetAmount == 1200)
        #expect(loaded.targetDate == targetDate)
    }
}
