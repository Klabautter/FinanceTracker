import Foundation
import Testing

@testable import FinanceTracker

/// MacUX-Perf: Eigene Edits des Transaktions-Screens dürfen keinen
/// Full-Refetch auslösen (Zeile ist bereits in-memory aktualisiert)
/// nur externe Änderungen (Import, andere Screens) triggern `.refresh()`.
/// Die View entscheidet über `dataRevision != lastLocalRevision`.
@MainActor
@Suite("TransactionsRefreshSkip")
struct TransactionsRefreshSkipTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Monats-Drilldown bewahrt Konten-, Kategorien- und Quellenfilter und lässt sich entfernen")
    func inheritedAnalyticsScope() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Scope", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        let date = Date()
        let interval = DateInterval(start: date.addingTimeInterval(-60), end: date.addingTimeInterval(60))
        let matching = Transaction(accountID: account.id, source: .demo, status: .booked,
                                   amount: Money(amount: -10, currency: .eur), bookedAt: date,
                                   categoryID: Category.groceries.id)
        let otherAccount = Transaction(accountID: UUID(), source: .demo, status: .booked,
                                       amount: Money(amount: -20, currency: .eur), bookedAt: date,
                                       categoryID: Category.groceries.id)
        let otherSource = Transaction(accountID: account.id, source: .manual, status: .booked,
                                      amount: Money(amount: -30, currency: .eur), bookedAt: date,
                                      categoryID: Category.groceries.id)
        let otherCategory = Transaction(accountID: account.id, source: .demo, status: .booked,
                                        amount: Money(amount: -40, currency: .eur), bookedAt: date,
                                        categoryID: Category.restaurants.id)
        try await dependencies.transactionRepository.upsert([matching, otherAccount, otherSource, otherCategory])
        var query = TransactionQuery()
        query.accountIDs = [account.id]
        query.categoryIDs = [Category.groceries.id]
        query.sources = [.demo]
        let scope = AnalyticsScope(rangeTitle: "Test", query: query, accountNames: [account.name],
                                   categoryNames: ["Lebensmittel"], source: .demo).inMonth(interval)
        #expect(scope.query.accountIDs == query.accountIDs)
        let model = TransactionsModel(dependencies: dependencies)
        await model.setAnalyticsScope(scope).value
        #expect(model.visibleTransactions.map(\.id) == [matching.id])
        #expect(model.inheritedAnalyticsScope?.summary.contains(account.name) == true)
        await model.setMonthFilter(nil)?.value
        #expect(model.inheritedAnalyticsScope == nil)
        #expect(model.visibleTransactions.count == 4)
    }

    @Test("Nach Refresh und eigenem Edit sind Revisionen identisch (Skip), externer Bump weicht ab (Refresh)")
    func localEditsSkipExternalChangesRefresh() async throws {
        let dependencies = try makeDependencies()
        let model = TransactionsModel(dependencies: dependencies)

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)
        try await dependencies.transactionRepository.upsert([
            Transaction(
                id: UUID(),
                accountID: account.id,
                source: .demo,
                externalID: "skip-1",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -Decimal(10), currency: .eur),
                bookedAt: Date(),
                rawDescription: "x",
                rawMerchantName: "X",
                merchantDisplayName: "X"
            )
        ])

        await model.refresh()
        #expect(model.hasLoadedData)

        // Frisch geladen: View darf nicht noch einmal refreshen.
        #expect(model.dataRevision == model.lastLocalRevision)

        // Eigener Edit: Revisionen bleiben identisch → Skip.
        let txn = try #require(model.visibleTransactions.first)
        await model.toggleReviewed(txn, reviewed: true)
        #expect(model.dataRevision > 0)
        #expect(model.dataRevision == model.lastLocalRevision, "Eigener Edit darf keinen External-Refresh triggern")

        // Externer Bump (z. B. Import in anderem Screen): abweichend → Refresh.
        dependencies.changeTracker.markChanged()
        #expect(model.dataRevision != model.lastLocalRevision)
    }
}
