#if DEBUG
import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("FinanceIntents")
struct FinanceIntentsTests {
    @Test("Kurzbefehl nutzt dieselben Monatszahlen wie die Übersicht")
    func summaryMatchesDashboard() async throws {
        let store = try SwiftDataStore(inMemory: true)
        PreviewDependencies.seedDemoData(into: store.container)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let summary = try await MonthSummary.current(dependencies: dependencies)
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        #expect(summary.spending == model.spendingPace?.currentTotal)
        #expect(summary.plan?.free == model.plan?.free)
        #expect(summary.spending > 0)
    }

    @Test("Ohne Buchungen meldet der Kurzbefehl das statt 0 €")
    func emptyStoreSaysSo() async throws {
        let dependencies = try AppDependencies.inMemory()
        await #expect(throws: FinanceIntentError.noData) {
            _ = try await MonthSummary.current(dependencies: dependencies)
        }
    }

    @Test("Ein Ladefehler heißt nicht „keine Transaktionen“")
    func loadFailureIsNotEmpty() async throws {
        let dependencies = try AppDependencies.inMemory().replacing(transactions: BrokenReadRepository())
        await #expect(throws: FinanceIntentError.loadFailed) {
            _ = try await MonthSummary.current(dependencies: dependencies)
        }
    }
}
#endif
