import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// P1 #3–#5: „Weitere Kategorien“-Drilldown, Deep-Link-Routen und das
/// Transaktionsdetail nach Löschen/Bearbeiten.
@MainActor
@Suite("Prio1NavigationAndDetail")
struct Prio1NavigationAndDetailTests {

    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func expense(
        account: Account,
        categoryID: UUID? = nil,
        source: TransactionSource = .demo,
        bookedAt: Date = Date(),
        merchant: String = "Händler"
    ) -> Transaction {
        Transaction(
            id: UUID(),
            accountID: account.id,
            source: source,
            externalID: UUID().uuidString,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(10), currency: .eur),
            bookedAt: bookedAt,
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant,
            categoryID: categoryID
        )
    }

    // MARK: - P1 #3: „Weitere Kategorien“

    private func total(_ id: UUID?, _ amount: Decimal) -> CategoryTotal {
        CategoryTotal(categoryID: id, name: id?.uuidString ?? "Ohne Kategorie", amount: amount)
    }

    @Test("Sammelposten liefert genau die kleineren Kategorien, nie pauschal „Ohne Kategorie“")
    func remainderCategoryIDsAreExplicit() {
        let top = (0..<8).map { total(UUID(), Decimal(100 - $0)) }
        let small1 = UUID()
        let small2 = UUID()
        let ids = AnalyticsModel.remainderCategoryIDs(in: top + [total(small1, 5), total(small2, 4)])
        #expect(ids == [small1, small2])
        #expect(!ids.contains(nil))

        // Liegt „Ohne Kategorie“ selbst unter den kleineren, gehört es dazu.
        let withUncategorized = AnalyticsModel.remainderCategoryIDs(in: top + [total(small1, 5), total(nil, 3)])
        #expect(withUncategorized == [small1, nil])

        // Bis acht Kategorien gibt es keinen Sammelposten.
        #expect(AnalyticsModel.remainderCategoryIDs(in: top).isEmpty)
    }

    @Test("Auflösung: echte Kategorien mit Unterkategorien, nil nur wenn gewählt")
    func resolvedCategoryIDsIncludeDescendants() {
        let parent = Category(name: "Freizeit", systemIconName: "star")
        var child = Category(name: "Kino", systemIconName: "film")
        child.parentID = parent.id
        let other = Category(name: "Bücher", systemIconName: "book")
        let categories = [parent, child, other]

        let resolved = CategoryDrilldownModel.resolvedCategoryIDs([parent.id, other.id], in: categories)
        #expect(resolved == [parent.id, child.id, other.id])
        #expect(!resolved.contains(nil))

        #expect(CategoryDrilldownModel.resolvedCategoryIDs([nil], in: categories) == [nil])
        #expect(CategoryDrilldownModel.resolvedCategoryIDs([other.id, nil], in: categories) == [other.id, nil])
    }

    @Test("Drilldown mehrerer Kategorien zeigt deren Buchungen, keine unkategorisierten")
    func multiCategoryDrilldownExcludesUncategorized() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        let books = Category(name: "Bücher", systemIconName: "book")
        let games = Category(name: "Spiele", systemIconName: "gamecontroller")
        let rent = Category(name: "Miete", systemIconName: "house")
        try await dependencies.categoryRepository.upsert([books, games, rent])

        let bookTxn = expense(account: account, categoryID: books.id)
        let gameTxn = expense(account: account, categoryID: games.id)
        let rentTxn = expense(account: account, categoryID: rent.id)
        let uncategorized = expense(account: account)
        try await dependencies.transactionRepository.upsert([bookTxn, gameTxn, rentTxn, uncategorized])

        let interval = DateInterval(start: Date().addingTimeInterval(-86_400), end: Date().addingTimeInterval(86_400))
        let model = CategoryDrilldownModel(
            categoryIDs: [books.id, games.id],
            dateInterval: interval,
            currency: .eur,
            dependencies: dependencies
        )
        await model.load()

        #expect(model.loadState == .loaded)
        #expect(Set(model.transactions.map(\.id)) == [bookTxn.id, gameTxn.id])
        // Sammelposten bekommt keine Einzelfarbe.
        #expect(model.category == nil)

        // Mit nil in der Auswahl kommen die unkategorisierten hinzu.
        let withNil = CategoryDrilldownModel(
            categoryIDs: [books.id, nil],
            dateInterval: interval,
            currency: .eur,
            dependencies: dependencies
        )
        await withNil.load()
        #expect(Set(withNil.transactions.map(\.id)) == [bookTxn.id, uncategorized.id])
    }

    // MARK: - P1 #4: Routen und Deep-Link-Ziel

    @Test("Transaktionsansicht konsumiert nur eigene Routen")
    func routeOwnership() {
        #expect(TransactionsView.ownsRoute(.transaction(UUID())))
        #expect(TransactionsView.ownsRoute(.tag(UUID())))
        #expect(TransactionsView.ownsRoute(.reviewQueue))
        #expect(TransactionsView.ownsRoute(.transactionsMonth(DateInterval(start: Date(), duration: 60))))
        #expect(!TransactionsView.ownsRoute(.category(UUID())))
        #expect(!TransactionsView.ownsRoute(.account(UUID())))
        #expect(!TransactionsView.ownsRoute(.settings))
        #expect(!TransactionsView.ownsRoute(.section(.overview)))
    }

    /// 305 Buchungen; die älteste liegt nicht auf der ersten Seite (300).
    private func seedBeyondFirstPage(_ dependencies: AppDependencies) async throws -> (Account, Transaction) {
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let now = Date()
        var rows = (0..<304).map { index in
            expense(account: account, source: .manual, bookedAt: now.addingTimeInterval(-Double(index) * 3_600))
        }
        let oldest = expense(
            account: account,
            source: .manual,
            bookedAt: now.addingTimeInterval(-400 * 86_400),
            merchant: "Alter Händler"
        )
        rows.append(oldest)
        try await dependencies.transactionRepository.upsert(rows)
        return (account, oldest)
    }

    @Test("Deep-Link auf eine Buchung hinter der ersten Seite lädt sie einzeln nach")
    func focusLoadsTransactionBeyondFirstPage() async throws {
        let dependencies = try makeDependencies()
        let (_, oldest) = try await seedBeyondFirstPage(dependencies)
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()
        #expect(model.transaction(withID: oldest.id) == nil)

        let result = await model.focus(transactionID: oldest.id)
        #expect(result == .loadedSeparately)
        #expect(model.transaction(withID: oldest.id) != nil)

        // Ein Neuladen (erste Seite) behält das Ziel, solange es gebunden ist.
        await model.refresh()
        #expect(model.transaction(withID: oldest.id) != nil)
        #expect(model.transactions.filter { $0.id == oldest.id }.count == 1)

        // Nachladen der nächsten Seite: die Buchung erscheint nicht doppelt.
        let last = try #require(model.transactions.last)
        await model.loadMoreIfNeeded(for: last)
        #expect(model.transactions.filter { $0.id == oldest.id }.count == 1)
        #expect(model.transactions.count == 305)
    }

    @Test("Deep-Link auf eine von der Suche verdeckte Buchung setzt die Suche zurück")
    func focusClearsHidingSearch() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        let bakery = expense(account: account, merchant: "Bäckerei")
        let target = expense(account: account, merchant: "Kino")
        try await dependencies.transactionRepository.upsert([bakery, target])

        let model = TransactionsModel(dependencies: dependencies)
        model.searchText = "Bäckerei"
        await model.refresh()
        #expect(model.transaction(withID: target.id) == nil)

        let result = await model.focus(transactionID: target.id)
        #expect(result == .revealedByClearingFilters)
        #expect(model.searchText.isEmpty)
        #expect(model.visibleTransactions.contains { $0.id == target.id })
    }

    @Test("Deep-Link auf eine unbekannte Buchung meldet einen Fehler statt still nichts")
    func focusUnknownTransaction() async throws {
        let dependencies = try makeDependencies()
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()
        let result = await model.focus(transactionID: UUID())
        #expect(result == .notFound)
        #expect(model.actionError != nil)
        #expect(model.pinnedTransactionID == nil)
    }

    // MARK: - P1 #5: Detail nach Bearbeiten und Löschen

    @Test("Einzel-Detail bleibt nach refresh() bei seiner Buchung statt Seite 1")
    func singleTransactionSurvivesRefresh() async throws {
        let dependencies = try makeDependencies()
        let (_, oldest) = try await seedBeyondFirstPage(dependencies)
        let model = TransactionsModel(dependencies: dependencies)

        await model.load(transactionID: oldest.id)
        #expect(model.transaction(withID: oldest.id) != nil)

        // So ruft der Bearbeiten-Dialog nach dem Speichern auf.
        await model.refresh()
        #expect(model.loadState == .loaded)
        #expect(model.transactions.map(\.id) == [oldest.id])
    }

    @Test("Löschen im Einzel-Detail markiert die Buchung als gelöscht (kein endloser Spinner)")
    func deletionInSingleContext() async throws {
        let dependencies = try makeDependencies()
        let (_, oldest) = try await seedBeyondFirstPage(dependencies)
        let model = TransactionsModel(dependencies: dependencies)
        await model.load(transactionID: oldest.id)
        let loaded = try #require(model.transaction(withID: oldest.id))

        await model.deleteManualTransaction(loaded)

        #expect(model.transaction(withID: oldest.id) == nil)
        #expect(model.wasDeleted(oldest.id))
        // Geladen ohne Inhalt → Leerzustand „gelöscht“, nicht „lädt“.
        #expect(ScreenState(load: model.loadState, hasContent: false) == .empty)

        // Rückgängig holt sie zurück und hebt die Markierung auf.
        await model.undo()
        #expect(!model.wasDeleted(oldest.id))
        #expect(model.transaction(withID: oldest.id) != nil)
    }

    @Test("Gebundenes iOS-Detail bleibt nach einem Neuladen auflösbar")
    func pinnedListTransactionSurvivesRefresh() async throws {
        let dependencies = try makeDependencies()
        let (_, oldest) = try await seedBeyondFirstPage(dependencies)
        let model = TransactionsModel(dependencies: dependencies)
        await model.refresh()
        let last = try #require(model.transactions.last)
        await model.loadMoreIfNeeded(for: last)
        #expect(model.transaction(withID: oldest.id) != nil)

        await model.keepResolvable(transactionID: oldest.id)
        await model.refresh()
        #expect(model.transaction(withID: oldest.id) != nil)

        // Ohne Bindung fällt sie beim nächsten Neuladen wieder heraus.
        model.unpin(transactionID: oldest.id)
        await model.refresh()
        #expect(model.transaction(withID: oldest.id) == nil)
    }
}
