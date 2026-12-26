import Foundation
import Testing

@testable import FinanceTracker

/// Jeder gesetzte Filter muss sichtbar und einzeln entfernbar sein, auch
/// ohne Treffer: Sonst sitzt man im leeren Ergebnis fest.
@MainActor
@Suite("Transaktionen: gesetzte Filter")
struct TransactionActiveFilterTests {
    private func makeModel(transactionCount: Int = 3, tagged: Int = 0) async throws -> (TransactionsModel, FinanceTracker.Tag) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let tag = FinanceTracker.Tag(name: "Urlaub")
        try await dependencies.tagRepository.upsert([tag])
        let transactions = (0..<transactionCount).map { index in
            Transaction(
                accountID: account.id,
                source: .manual,
                amount: Money(amount: -10, currency: .eur),
                bookedAt: Date().addingTimeInterval(Double(-index) * 3600),
                rawMerchantName: "Händler \(index)",
                tagIDs: index < tagged ? [tag.id] : []
            )
        }
        try await dependencies.transactionRepository.upsert(transactions)
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()
        return (model, tag)
    }

    @Test("„Vorgemerkt“ ohne Treffer: Filter bleibt sichtbar und führt zurück")
    func pendingWithoutResultsCanBeCleared() async throws {
        let (model, _) = try await makeModel()
        model.filterStatus = .pending
        await model.filterReloadTask?.value
        #expect(model.transactions.isEmpty)
        #expect(model.activeFilters == [.status(.pending)])
        #expect(!model.hasNoTransactionsAtAll, "Keine Treffer ist nicht „keine Daten“")

        model.clearFilter(.status(.pending))
        await model.filterReloadTask?.value
        #expect(model.activeFilters.isEmpty)
        #expect(model.transactions.count == 3)
    }

    @Test("Jede Filterart erscheint und lässt sich einzeln entfernen")
    func everyFilterIsListedAndClearable() async throws {
        let (model, tag) = try await makeModel()
        model.filterCategoryID = UUID()
        model.filterTagIDs = [tag.id]
        model.filterAccountID = UUID()
        model.filterPeriod = .custom
        for status in TransactionStatus.allCases {
            model.filterStatus = status
            #expect(model.activeFilters.contains(.status(status)))
        }
        #expect(model.activeFilterCount == 5)
        #expect(model.activeFilters.allSatisfy { !model.title(for: $0).isEmpty })

        for filter in model.activeFilters { model.clearFilter(filter) }
        #expect(model.activeFilters.isEmpty)
        await model.filterReloadTask?.value
    }

    @Test("Entfernter Tag-Filter lädt wieder alle Buchungen")
    func clearingTagReloadsEverything() async throws {
        let (model, tag) = try await makeModel(transactionCount: 5, tagged: 2)
        model.filterTagIDs = [tag.id]
        await model.filterReloadTask?.value
        #expect(model.visibleTransactions.count == 2)

        model.clearFilter(.tag(tag.id))
        await model.filterReloadTask?.value
        #expect(model.visibleTransactions.count == 5)
    }

    @Test("Leerer Bestand wird als „keine Daten“ erkannt")
    func emptyStoreIsRecognised() async throws {
        let (model, _) = try await makeModel(transactionCount: 0)
        #expect(model.loadState == .loaded)
        #expect(model.hasNoTransactionsAtAll)
    }
}
