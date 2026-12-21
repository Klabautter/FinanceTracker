import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// WP16: Analytics-Cache, bounded LRU, Revision-Invalidierung, Cache-Hits.
final class CountingTransactionRepository: TransactionRepository, @unchecked Sendable {
    let base: any TransactionRepository
    private let lock = NSLock()
    private var callCountStorage = 0

    var callCount: Int {
        lock.withLock { callCountStorage }
    }

    init(base: any TransactionRepository) {
        self.base = base
    }

    func transactions(matching query: TransactionQuery) async throws -> [Transaction] {
        lock.withLock { callCountStorage += 1 }
        return try await base.transactions(matching: query)
    }

    func transactionPage(
        matching query: TransactionQuery,
        sort: TransactionSortOrder,
        offset: Int,
        limit: Int
    ) async throws -> TransactionPage {
        try await base.transactionPage(matching: query, sort: sort, offset: offset, limit: limit)
    }

    func transactions(accountID: UUID, source: TransactionSource) async throws -> [Transaction] {
        try await base.transactions(accountID: accountID, source: source)
    }

    func recentTransactions(limit: Int) async throws -> [Transaction] {
        try await base.recentTransactions(limit: limit)
    }

    func transaction(id: UUID) async throws -> Transaction? {
        try await base.transaction(id: id)
    }

    func upsert(_ transactions: [Transaction]) async throws {
        try await base.upsert(transactions)
    }

    func deleteTransactions(importBatchID: UUID) async throws {
        try await base.deleteTransactions(importBatchID: importBatchID)
    }

    func deleteTransactions(ids: Set<UUID>) async throws {
        try await base.deleteTransactions(ids: ids)
    }

    func count() async throws -> Int {
        try await base.count()
    }

    func deleteAll() async throws {
        try await base.deleteAll()
    }

    func deleteAllDemoTransactions() async throws {
        try await base.deleteAllDemoTransactions()
    }
}

@MainActor
@Suite("AnalyticsCache")
struct AnalyticsCacheTests {

    private func makeDependencies(
        baseCurrency: CurrencyCode = .eur
    ) throws -> (AppDependencies, CountingTransactionRepository) {
        let store = try SwiftDataStore(inMemory: true)
        var dependencies = AppDependencies.make(container: store.container, baseCurrency: baseCurrency)
        let counting = CountingTransactionRepository(base: dependencies.transactionRepository)
        dependencies = AppDependencies(
            transactionRepository: counting,
            transactionAnnotationRepository: dependencies.transactionAnnotationRepository,
            transactionCollectionRepository: dependencies.transactionCollectionRepository,
            transactionCollectionOverrideRepository: dependencies.transactionCollectionOverrideRepository,
            accountRepository: dependencies.accountRepository,
            categoryRepository: dependencies.categoryRepository,
            merchantRepository: dependencies.merchantRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            connectionRepository: dependencies.connectionRepository,
            budgetRepository: dependencies.budgetRepository,
            tagRepository: dependencies.tagRepository,
            transactionSplitRepository: dependencies.transactionSplitRepository,
            sharedExpenseShareRepository: dependencies.sharedExpenseShareRepository,
            recurringCommitmentRepository: dependencies.recurringCommitmentRepository,
            transactionAttachmentRepository: dependencies.transactionAttachmentRepository,
            bankProviderFactory: dependencies.bankProviderFactory,
            importProviders: dependencies.importProviders,
            changeTracker: dependencies.changeTracker,
            baseCurrency: baseCurrency,
            notificationScheduler: dependencies.notificationScheduler
        )
        return (dependencies, counting)
    }

    @Test("Same request nutzt den Cache, kein zweiter DB-Query")
    func cacheHitAvoidsSecondQuery() async throws {
        let (dependencies, counting) = try makeDependencies()
        let model = AnalyticsModel(dependencies: dependencies)

        await model.load()
        let afterFirst = counting.callCount
        #expect(afterFirst > 0)

        await model.load() // gleicher Key → Cache-Hit
        #expect(counting.callCount == afterFirst)
    }

    @Test("Unterschiedliche Filter → separate Cache-Einträge, Rückkehr = Hit")
    func differentFiltersSeparate() async throws {
        let (dependencies, counting) = try makeDependencies()
        let model = AnalyticsModel(dependencies: dependencies)

        let filterA = Set([UUID()])
        let filterB = Set([UUID()])

        model.filterCategoryIDs = filterA
        await model.load()
        let afterA = counting.callCount

        model.filterCategoryIDs = filterB
        await model.load()
        #expect(counting.callCount > afterA)

        // Zurück zu A → Cache-Hit (beide Einträge leben), kein neuer Query.
        let beforeReturn = counting.callCount
        model.filterCategoryIDs = filterA
        await model.load()
        #expect(counting.callCount == beforeReturn)
    }

    @Test("Filter hin und zurück stellt auch den Snapshot der Vorperiode wieder her")
    func returningToFilterRestoresPreviousSnapshot() async throws {
        let (dependencies, counting) = try makeDependencies()
        let accountA = Account(name: "A", type: .checking, currency: .eur, source: .demo)
        let accountB = Account(name: "B", type: .checking, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([accountA, accountB])

        let calendar = Calendar(identifier: .gregorian)
        // Anfang der Vorperiode: Der Trend vergleicht nur mit gedeckten Perioden.
        let monthStart = try #require(calendar.date(from: calendar.dateComponents([.year, .month], from: Date())))
        let previousStart = try #require(calendar.date(byAdding: .month, value: -5, to: monthStart))
        let previousDate = try #require(calendar.date(byAdding: .day, value: 3, to: previousStart))
        func expense(_ amount: Decimal, account: Account, date: Date) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -amount, currency: .eur),
                bookedAt: date,
                rawMerchantName: "Test"
            )
        }
        try await dependencies.transactionRepository.upsert([
            expense(100, account: accountA, date: Date()),
            expense(25, account: accountA, date: previousDate),
            expense(200, account: accountB, date: Date()),
            expense(100, account: accountB, date: previousDate)
        ])

        let model = AnalyticsModel(dependencies: dependencies, calendar: calendar)
        model.range = .last3Months
        model.filterAccountIDs = [accountA.id]
        await model.load()
        #expect(model.snapshot?.totalSpending == 100)
        #expect(model.previousSnapshot?.totalSpending == 25)

        model.filterAccountIDs = [accountB.id]
        await model.load()
        #expect(model.snapshot?.totalSpending == 200)
        #expect(model.previousSnapshot?.totalSpending == 100)

        let callsBeforeReturn = counting.callCount
        model.filterAccountIDs = [accountA.id]
        await model.load()

        #expect(counting.callCount == callsBeforeReturn)
        #expect(model.snapshot?.totalSpending == 100)
        #expect(model.previousSnapshot?.totalSpending == 25)
        #expect(model.spendingTrendPercent == 3)
    }

    @Test("Data-Revision-Wechsel invalidiert den Cache")
    func revisionInvalidates() async throws {
        let (dependencies, counting) = try makeDependencies()
        let model = AnalyticsModel(dependencies: dependencies)

        await model.load()
        let afterFirst = counting.callCount

        await model.load()
        #expect(counting.callCount == afterFirst) // Cache-Hit

        dependencies.changeTracker.markChanged() // Revision ++
        await model.load()
        #expect(counting.callCount > afterFirst) // Cache invalidiert → neu geladen
    }

    @Test("LRU: über Kapazität hinaus wird der älteste Eintrag verdrängt")
    func lruEviction() async throws {
        let (dependencies, counting) = try makeDependencies()
        let model = AnalyticsModel(dependencies: dependencies)

        let filterSets: [Set<UUID>] = (0..<8).map { _ in [UUID()] }
        for set in filterSets {
            model.filterCategoryIDs = set
            await model.load()
        }
        let afterAll = counting.callCount

        // Erster Filter erneut → wurde verdrängt → neuer DB-Query.
        model.filterCategoryIDs = filterSets[0]
        await model.load()
        #expect(counting.callCount > afterAll)

        // Letzter Filter ist noch gecacht → Cache-Hit.
        let beforeLast = counting.callCount
        model.filterCategoryIDs = filterSets[7]
        await model.load()
        #expect(counting.callCount == beforeLast)
    }
}

/// Monatsauswahl im Diagramm: Kennzahlen folgen dem Monat, die Reihe bleibt.
@MainActor
@Suite("AnalyticsMonthSelection")
struct AnalyticsMonthSelectionTests {
    private struct FixedRates: FXRateProvider {
        func snapshot() async -> FXRateSnapshot {
            FXRateSnapshot(eurPerUnit: [.usd: Decimal(9) / 10], source: .live)
        }
    }

    /// Ältester Monat: 100 EUR (30 Essen, 70 Wohnen als Split), 10 USD
    /// Essen, 1000 EUR Einnahme, dazu eine ausgeschlossene Buchung.
    /// Mittlerer Monat leer, aktueller Monat 40 EUR Wohnen bei Konto B.
    private struct Fixture {
        let model: AnalyticsModel
        let dependencies: AppDependencies
        let calendar: Calendar
        let oldest: Date
        let empty: Date
        let current: Date
        let accountA: Account
        let accountB: Account
        let food: FinanceTracker.Category
        let home: FinanceTracker.Category
    }

    private func makeFixture() async throws -> Fixture {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container, baseCurrency: .eur, fxRateProvider: FixedRates()
        )
        let calendar = Calendar(identifier: .gregorian)
        let current = try #require(calendar.date(from: calendar.dateComponents([.year, .month], from: Date())))
        let empty = try #require(calendar.date(byAdding: .month, value: -1, to: current))
        let oldest = try #require(calendar.date(byAdding: .month, value: -2, to: current))
        let accountA = Account(name: "A", type: .checking, currency: .eur, source: .demo)
        let accountB = Account(name: "B", type: .checking, currency: .eur, source: .demo)
        let food = FinanceTracker.Category(name: "Essen", systemIconName: "cart")
        let home = FinanceTracker.Category(name: "Wohnen", systemIconName: "house")
        try await dependencies.accountRepository.upsert([accountA, accountB])
        try await dependencies.categoryRepository.upsert([food, home])

        func booking(
            _ amount: Decimal, _ currency: CurrencyCode = .eur, kind: TransactionKind = .purchase,
            account: Account, date: Date, merchant: String, category: UUID? = nil
        ) -> Transaction {
            Transaction(
                accountID: account.id, source: .demo, externalID: UUID().uuidString,
                status: .booked, kind: kind, amount: Money(amount: amount, currency: currency),
                bookedAt: date, rawMerchantName: merchant, categoryID: category
            )
        }
        // Erster und letzter Augenblick des Monats prüfen beide Grenzen.
        let lastMoment = empty.addingTimeInterval(-1)
        let split = booking(-100, account: accountA, date: oldest, merchant: "Kaufhaus")
        let excluded = booking(-500, account: accountA, date: oldest, merchant: "Ausgeschlossen", category: food.id)
        try await dependencies.transactionRepository.upsert([
            split,
            excluded,
            booking(-10, .usd, account: accountA, date: lastMoment, merchant: "Diner", category: food.id),
            booking(1000, kind: .income, account: accountA, date: oldest, merchant: "Arbeitgeber"),
            booking(-40, account: accountB, date: current, merchant: "Baumarkt", category: home.id)
        ])
        try await dependencies.transactionSplitRepository.upsert([
            TransactionSplitLine(parentTransactionID: split.id, amount: 30, categoryID: food.id),
            TransactionSplitLine(parentTransactionID: split.id, amount: 70, categoryID: home.id)
        ])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: excluded.id, excludedFromAnalytics: true)
        ])

        let model = AnalyticsModel(dependencies: dependencies, calendar: calendar)
        model.range = .last3Months
        await model.load()
        return Fixture(
            model: model, dependencies: dependencies, calendar: calendar,
            oldest: oldest, empty: empty, current: current,
            accountA: accountA, accountB: accountB, food: food, home: home
        )
    }

    @Test("Monat setzt Umsätze, FX, Kategorien, Händler und Buchungsbereich, die Reihe bleibt")
    func selectionUpdatesEverythingButTheSeries() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        let points = model.displayedMonthlyPoints
        let total = try #require(model.snapshot)
        let totalScope = try #require(model.scope)
        #expect(model.displayedSnapshot == total)
        #expect(model.displayedScope == totalScope)
        #expect(total.totalSpending == 149)
        #expect(points.map(\.monthStart) == [fixture.oldest, fixture.empty, fixture.current])

        // Ein beliebiger Tag im Monat genügt.
        model.selectMonth(fixture.oldest.addingTimeInterval(5 * 86_400))
        #expect(model.selectedMonth == fixture.oldest)
        let month = try #require(model.displayedSnapshot)
        #expect(month.totalSpending == 109)
        #expect(month.totalIncome == 1000)
        #expect(month.transactionCount == 3)
        #expect(month.convertedForeignTransactionCount == 1)
        #expect(month.convertedCurrencies == [.usd])
        #expect(model.categoryPieItems.map(\.categoryID) == [fixture.home.id, fixture.food.id])
        #expect(model.categoryPieItems.map(\.amount) == [70, 39])
        #expect(model.topMerchants.map(\.name) == ["Kaufhaus", "Diner"])
        #expect(model.displayedScope?.query.dateInterval == DateInterval(start: fixture.oldest, end: fixture.empty))

        #expect(model.snapshot == total)
        #expect(model.scope == totalScope)
        #expect(model.displayedMonthlyPoints == points)

        model.selectMonth(fixture.current)
        #expect(model.displayedSnapshot?.totalSpending == 40)
        #expect(model.displayedSnapshot?.convertedForeignTransactionCount == 0)

        model.selectMonth(fixture.current)
        #expect(model.selectedMonth == nil)
        #expect(model.displayedSnapshot == total)
        #expect(model.displayedScope == totalScope)

        model.selectMonth(fixture.oldest)
        model.selectMonth(nil)
        #expect(model.selectedMonth == nil)
    }

    @Test("Jeder Monat stimmt mit seinem Balken überein")
    func monthsMatchTheirPoints() async throws {
        let model = try await makeFixture().model
        for point in model.monthlyPoints {
            model.selectMonth(point.monthStart)
            #expect(model.selectedMonth == point.monthStart)
            #expect(model.displayedSnapshot?.totalSpending == point.spending)
            #expect(model.displayedSnapshot?.totalIncome == point.income)
        }
    }

    @Test("Leerer Monat ist wählbar, Monate außerhalb des Zeitraums nicht")
    func emptyAndOutsideMonths() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.selectMonth(fixture.empty)
        #expect(model.selectedMonth == fixture.empty)
        #expect(model.displayedSnapshot?.transactionCount == 0)
        #expect(model.displayedSnapshot?.totalSpending == 0)
        #expect(model.categoryPieItems.isEmpty)
        #expect(model.topMerchants.isEmpty)
        #expect(model.displayedMonthlyPoints.count == 3)

        let outside = try #require(fixture.calendar.date(byAdding: .month, value: -3, to: fixture.current))
        model.selectMonth(outside)
        #expect(model.selectedMonth == fixture.empty)
    }

    @Test("Filter behalten den Monat, auch leer und aus dem Cache")
    func filtersKeepSelection() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.selectMonth(fixture.oldest)

        model.filterCategoryIDs = [fixture.food.id]
        model.filtersChanged()
        // Bis zum neuen Ergebnis steht nichts Altes unter dem neuen Filter.
        #expect(model.displayedSnapshot == nil)
        #expect(model.displayedScope == nil)
        while model.isLoading { await Task.yield() }
        #expect(model.selectedMonth == fixture.oldest)
        #expect(model.displayedSnapshot?.totalSpending == 39)
        #expect(model.categoryPieItems.map(\.categoryID) == [fixture.food.id])
        #expect(model.displayedScope?.query.categoryIDs == [fixture.food.id])

        model.filterCategoryIDs = []
        model.filterAccountIDs = [fixture.accountB.id]
        await model.load()
        #expect(model.selectedMonth == fixture.oldest)
        #expect(model.displayedSnapshot?.transactionCount == 0)
        #expect(model.snapshot?.totalSpending == 40)

        model.filterAccountIDs = []
        await model.load()
        #expect(model.selectedMonth == fixture.oldest)
        #expect(model.displayedSnapshot?.totalSpending == 109)
    }

    @Test("Buchungen zum Saldo behalten Monat, Kategorieanteil, Gegenwert und Ausschlüsse")
    func scopedCashflowBookings() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.selectMonth(fixture.oldest)
        for filter in [Set<UUID>(), Set([fixture.food.id])] {
            model.filterCategoryIDs = filter
            await model.load()
            let scope = try #require(model.displayedScope)
            let interval = try #require(scope.query.dateInterval)
            let bookings = CategoryDrilldownModel(
                categoryIDs: [], dateInterval: interval, currency: model.currency,
                dependencies: fixture.dependencies, pageSize: 1, scope: scope,
                kind: .cashflow, converter: model.fxSnapshot?.converter
            )
            await bookings.load()
            while bookings.canLoadMore && bookings.actionError == nil { await bookings.loadNextPage() }
            #expect(bookings.actionError == nil)
            #expect(bookings.transactions.count == (filter.isEmpty ? 3 : 2))
            let snapshot = try #require(model.displayedSnapshot)
            #expect(bookings.totals == [Money(amount: snapshot.netCashflow, currency: .eur)])
            let diner = try #require(bookings.transactions.first { $0.effectiveMerchantName == "Diner" })
            #expect(bookings.rowAmounts(for: diner)?.originalAmount == Money(amount: -10, currency: .usd))
            let split = try #require(bookings.transactions.first { $0.effectiveMerchantName == "Kaufhaus" })
            #expect(bookings.hasSplitPortion(split.id) == !filter.isEmpty)
        }
    }

    @Test("Zeitraumwechsel löscht die Auswahl, auch bei Rückkehr über den Cache")
    func rangeChangeClearsSelection() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.selectMonth(fixture.oldest)

        model.range = .last3Months
        #expect(model.selectedMonth == fixture.oldest)
        model.range = .last6Months
        #expect(model.selectedMonth == nil)
        await model.load()
        #expect(model.displayedSnapshot == model.snapshot)

        model.range = .last3Months
        await model.load()
        #expect(model.selectedMonth == nil)
        #expect(model.displayedSnapshot?.totalSpending == 149)
    }

    @Test("Rückkehr behält die Auswahl, neue Daten aktualisieren den Monat")
    func reloadKeepsSelection() async throws {
        let fixture = try await makeFixture()
        let model = fixture.model
        model.selectMonth(fixture.oldest)
        await model.load()
        #expect(model.selectedMonth == fixture.oldest)
        #expect(model.displayedSnapshot?.totalSpending == 109)

        try await fixture.dependencies.transactionRepository.upsert([
            Transaction(
                accountID: fixture.accountA.id, source: .demo, externalID: UUID().uuidString,
                status: .booked, kind: .purchase, amount: Money(amount: -11, currency: .eur),
                bookedAt: fixture.oldest, rawMerchantName: "Neu", categoryID: fixture.food.id
            )
        ])
        fixture.dependencies.changeTracker.markChanged()
        await model.load()
        #expect(model.selectedMonth == fixture.oldest)
        #expect(model.displayedSnapshot?.totalSpending == 120)
    }
}
