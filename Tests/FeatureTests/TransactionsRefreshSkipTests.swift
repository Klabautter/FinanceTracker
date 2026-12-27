import Foundation
import Testing

@testable import FinanceTracker

/// MacUX-Perf: Eigene Edits des Transaktions-Screens dürfen keinen
/// Full-Refetch auslösen (Zeile ist bereits in-memory aktualisiert)
/// nur externe Änderungen (Import, andere Screens) triggern `.refresh()`.
/// Die View entscheidet über `dataRevision != loadedRevision`.
@MainActor
@Suite("TransactionsRefreshSkip")
struct TransactionsRefreshSkipTests {
    @Test("Monats-Drilldown bewahrt Konten-, Kategorien- und Quellenfilter und lässt sich entfernen")
    func inheritedAnalyticsScope() async throws {
        let dependencies = try AppDependencies.inMemory()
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
        let dependencies = try AppDependencies.inMemory()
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
        // Frisch geladen: View darf nicht noch einmal refreshen.
        #expect(model.dataRevision == model.loadedRevision)

        // Eigener Edit: Revisionen bleiben identisch → Skip.
        let txn = try #require(model.visibleTransactions.first)
        await model.toggleReviewed(txn, reviewed: true)
        #expect(model.dataRevision > 0)
        #expect(model.dataRevision == model.loadedRevision, "Eigener Edit darf keinen External-Refresh triggern")

        // Externer Bump (z. B. Import in anderem Screen): abweichend → Refresh.
        dependencies.changeTracker.markChanged()
        #expect(model.dataRevision != model.loadedRevision)

        // Ein eigener Edit davor verdeckt die fremde Änderung nicht.
        await model.toggleReviewed(try #require(model.visibleTransactions.first), reviewed: false)
        #expect(model.dataRevision != model.loadedRevision)

        await model.refresh()
        #expect(model.dataRevision == model.loadedRevision)
    }

    /// Hält gesuchte Seiten bzw. Speichervorgänge an, bis der Test öffnet.
    private struct GatedRepository: ForwardingTransactionRepository {
        let base: any TransactionRepository
        var searchGate: GatedTransactionRepository.Gate?
        var saveGate: GatedTransactionRepository.Gate?

        func transactionPage(
            matching query: TransactionQuery, sort: TransactionSortOrder, offset: Int, limit: Int
        ) async throws -> TransactionPage {
            let page = try await base.transactionPage(matching: query, sort: sort, offset: offset, limit: limit)
            if !query.searchText.isEmpty { await searchGate?.wait() }
            return page
        }

        func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws {
            await saveGate?.wait()
            try await base.save(transactions, annotations: annotations)
        }
    }

    private func seedTwo(
        searchGate: GatedTransactionRepository.Gate? = nil,
        saveGate: GatedTransactionRepository.Gate? = nil
    ) async throws -> (model: TransactionsModel, dependencies: AppDependencies, bakery: Transaction, cinema: Transaction) {
        let plain = try AppDependencies.inMemory()
        let dependencies = plain.replacing(transactions: GatedRepository(
            base: plain.transactionRepository, searchGate: searchGate, saveGate: saveGate
        ))
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        func purchase(_ merchant: String) -> Transaction {
            Transaction(
                accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                amount: Money(amount: -5, currency: .eur), bookedAt: Date(),
                rawDescription: merchant, rawMerchantName: merchant, merchantDisplayName: merchant
            )
        }
        let bakery = purchase("Bäckerei"), cinema = purchase("Kino")
        try await dependencies.transactionRepository.upsert([bakery, cinema])
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()
        return (model, dependencies, bakery, cinema)
    }

    @Test("Wechselt die Liste während des Speicherns, trifft die Änderung keine fremde Zeile")
    func editDuringRefreshKeepsRows() async throws {
        let gate = GatedTransactionRepository.Gate()
        let (model, dependencies, bakery, cinema) = try await seedTwo(saveGate: gate)
        let last = try #require(model.transactions.last)
        let other = last.id == bakery.id ? cinema : bakery

        let edit = Task { await model.toggleReviewed(last, reviewed: true) }
        await gate.untilSomeoneWaits()
        model.searchText = other.effectiveMerchantName
        await model.refresh()
        gate.open()
        await edit.value

        #expect(model.transactions.map(\.id) == [other.id])
        #expect(model.transactions.first?.reviewed == false)
        #expect(try await dependencies.transactionAnnotationRepository.annotation(transactionID: last.id)?.reviewed == true)
    }

    @Test("Ein eigener Edit während des Ladens lässt die Liste danach nachladen")
    func editDuringLoadIsNotMarkedAsSeen() async throws {
        let gate = GatedTransactionRepository.Gate()
        let (model, _, bakery, _) = try await seedTwo(searchGate: gate)
        model.searchText = bakery.effectiveMerchantName
        let load = Task { await model.refresh() }
        await gate.untilSomeoneWaits()
        await model.toggleReviewed(bakery, reviewed: true)
        gate.open()
        await load.value

        #expect(model.loadedRevision != model.dataRevision)
    }

    /// 650 Buchungen einer Kategorie, die neueste zuerst.
    private func seedLongList() async throws -> (model: TransactionsModel, dependencies: AppDependencies) {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert(Category.defaultCatalog())
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        try await dependencies.transactionRepository.upsert((0 ..< 650).map { index in
            Transaction(
                accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                amount: Money(amount: -5, currency: .eur), bookedAt: start.addingTimeInterval(-Double(index) * 3600),
                rawDescription: "Kauf \(index)", merchantDisplayName: "Laden \(index)", categoryID: Category.groceries.id
            )
        })
        let model = TransactionsModel(dependencies: dependencies)
        model.filterCategoryID = Category.groceries.id
        await model.filterChanged().value
        return (model, dependencies)
    }

    private func loadMore(_ model: TransactionsModel) async throws {
        await model.loadMoreIfNeeded(for: try #require(model.transactions.last))
    }

    @Test("Neu laden behält die Länge der Liste, eine andere Suche beginnt vorn")
    func refreshKeepsLoadedRange() async throws {
        let (model, dependencies) = try await seedLongList()
        try await loadMore(model)
        #expect(model.transactions.count == 600)

        dependencies.changeTracker.markChanged()
        await model.refreshIfStale()
        #expect(model.transactions.count == 600)
        #expect(model.dataRevision == model.loadedRevision)

        model.selectedSort = .dateAscending
        await model.filterChanged().value
        #expect(model.transactions.count == 300)
    }

    @Test("Zurück zur Liste ohne Änderung lädt nicht neu")
    func unchangedListIsNotReloaded() async throws {
        let (model, dependencies) = try await seedLongList()
        // An der Änderungsmeldung vorbei gelöscht: Nur ein neues Laden sähe es.
        let first = try #require(model.transactions.first)
        try await dependencies.transactionRepository.deleteTransactions(ids: [first.id])
        await model.refreshIfStale()
        #expect(model.transactions.first?.id == first.id)
    }

    @Test("Passen bearbeitete Zeilen nicht mehr zum Filter, fehlt beim Weiterladen keine")
    func loadMoreAfterEditsSkipsNothing() async throws {
        let (model, dependencies) = try await seedLongList()
        for transaction in Array(model.transactions.prefix(5)) {
            await model.changeCategory(transaction, to: Category.restaurants.id, offersMerchantChange: false)
        }
        for _ in 0 ..< 3 where model.canLoadMore { try await loadMore(model) }

        var query = TransactionQuery()
        query.categoryIDs = [Category.groceries.id]
        let matching = try await dependencies.transactionRepository.transactions(matching: query)
        #expect(matching.count == 645)
        #expect(Set(matching.map(\.id)).isSubset(of: Set(model.transactions.map(\.id))))
        #expect(Set(model.transactions.map(\.id)).count == model.transactions.count)
        #expect(!model.canLoadMore)
    }
}
