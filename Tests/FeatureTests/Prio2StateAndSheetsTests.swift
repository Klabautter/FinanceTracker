import Foundation
import Testing

@testable import FinanceTracker

/// Prio 2, Paket B: Ladezustände nach AGENTS #37 (eine Regel über
/// `ScreenState`, Ladefehler getrennt von Aktionsfehlern), der Ladewettlauf
/// der Übersicht und die eine item-basierte Sheet-Quelle der Analyse.
@MainActor
@Suite("Prio 2: Ladezustände und Sheets")
struct Prio2StateAndSheetsTests {
    private static func calendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    /// Eine Ausgabe je Tag über die letzten vier Monate, Konto mit Startsaldo.
    private static func seed(_ dependencies: AppDependencies, now: Date, calendar: Calendar) async throws {
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let rows = (1...120).map { day in
            Transaction(
                accountID: account.id, source: .manual, externalID: "p2-\(day)",
                status: .booked, kind: .purchase,
                amount: Money(amount: -Decimal(day % 30 + 1), currency: .eur),
                bookedAt: calendar.date(byAdding: .day, value: -day, to: now),
                rawDescription: "Laden \(day % 7)"
            )
        }
        try await dependencies.transactionRepository.upsert(rows)
    }

    // MARK: - Übersicht: Ladewettlauf

    @Test("Übersicht: Ein Monatswechsel während des Ladens wird nicht vom alten Lauf überschrieben")
    func staleLoadDoesNotOverwriteNewMonth() async throws {
        let dependencies = try makeDependencies()
        let calendar = Self.calendar()
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15, hour: 12)))
        try await Self.seed(dependencies, now: now, calendar: calendar)

        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        // Erstes Laden läuft, währenddessen wechselt der Monat. Egal wie sich
        // beide Läufe verschränken: Am Ende steht der Vormonat, ohne den
        // Gesamtstand des laufenden Monats.
        let first = Task { await model.load() }
        await Task.yield()
        await model.showPreviousMonth()
        await first.value

        let fresh = DashboardModel(dependencies: dependencies, calendar: calendar, now: { now })
        await fresh.showPreviousMonth()

        #expect(model.monthOffset == -1)
        #expect(model.loadState == .loaded)
        #expect(model.dashboardInterval == fresh.dashboardInterval)
        #expect(model.snapshot == fresh.snapshot)
        // Gesamtstand und Reichweite gibt es nur im laufenden Monat.
        #expect(model.liquidity == nil)
        #expect(model.runway == nil)
        #expect(model.loadGeneration >= 2)
    }

    @Test("Übersicht: Jeder Ladevorgang bekommt eine neue Nummer und endet geladen")
    func loadGenerationIncreasesAndStateSettles() async throws {
        let dependencies = try makeDependencies()
        let model = DashboardModel(dependencies: dependencies)
        #expect(model.loadState == .idle)
        #expect(!model.hasLoaded)

        await model.load()
        let afterFirst = model.loadGeneration
        #expect(afterFirst == 1)
        #expect(model.loadState == .loaded)
        #expect(model.hasLoaded)

        await model.load()
        #expect(model.loadGeneration == afterFirst + 1)
        #expect(model.loadState == .loaded)
        #expect(!model.fxIsLoading)
    }

    @Test("Übersicht: Erststart ist geladener Inhalt, Daten bleiben bei Fehlern sichtbar")
    func dashboardScreenResolution() async throws {
        let dependencies = try makeDependencies()
        let model = DashboardModel(dependencies: dependencies)
        await model.load()
        let snapshot = try #require(model.snapshot)
        #expect(!model.hasAnyTransactions)
        #expect(DashboardScreen(load: model.loadState, snapshot: model.snapshot, hasAnyTransactions: false) == .firstRun)

        #expect(DashboardScreen(load: .idle, snapshot: nil, hasAnyTransactions: false) == .loading)
        #expect(DashboardScreen(load: .loading, snapshot: nil, hasAnyTransactions: true) == .loading)
        #expect(DashboardScreen(load: .failed("x"), snapshot: nil, hasAnyTransactions: true) == .failed("x"))
        #expect(DashboardScreen(load: .loaded, snapshot: nil, hasAnyTransactions: true) == .empty)
        #expect(DashboardScreen(load: .loaded, snapshot: nil, hasAnyTransactions: false) == .firstRun)
        // Vorhandene Zahlen gewinnen: Nachladen und Nachladefehler zeigen
        // weiter die Übersicht (Fehler als Hinweis darüber).
        #expect(DashboardScreen(load: .loading, snapshot: snapshot, hasAnyTransactions: true) == .dashboard(snapshot))
        #expect(DashboardScreen(load: .failed("x"), snapshot: snapshot, hasAnyTransactions: true) == .dashboard(snapshot))
        #expect(DashboardScreen(load: .loaded, snapshot: snapshot, hasAnyTransactions: true).showsDashboardContent)
        #expect(!DashboardScreen(load: .loaded, snapshot: snapshot, hasAnyTransactions: false).showsDashboardContent)
    }

    // MARK: - Sammlungen: Kandidaten

    @Test("Sammlungen: Kandidaten-Ladefehler steht im eigenen Zustand, nicht in actionError")
    func candidateLoadFailureIsSeparateFromActionError() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let base = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await base.accountRepository.upsert([account])
        let collection = try TransactionCollection(
            name: "Reise", systemIconName: "tag",
            startDate: Date(timeIntervalSince1970: 1_780_000_000),
            endDateExclusive: Date(timeIntervalSince1970: 1_780_500_000),
            accountIDs: [account.id]
        )
        try await base.transactionCollectionRepository.upsert([collection])
        let dependencies = Self.replacingTransactionRepository(
            of: base,
            with: PageFailingTransactionRepository(base: base.transactionRepository)
        )

        let model = PocketsModel(dependencies: dependencies)
        await model.load()
        #expect(model.loadState == .loaded)
        model.selectedCollectionID = collection.id

        await model.loadCandidates(searchText: "Hotel")

        #expect(model.candidatesLoadState == .failed(String(localized: "Verfügbare Transaktionen konnten nicht geladen werden.")))
        #expect(model.actionError == nil)
        #expect(model.loadState == .loaded)
        #expect(!model.isLoadingCandidates)
        if case .failed = model.candidatesScreenState {} else {
            Issue.record("Kandidaten-Picker muss den Ladefehler zeigen, nicht den Leerzustand")
        }

        // Erneut laden nutzt dieselbe Suche und bleibt im eigenen Zustand.
        await model.retryCandidates()
        #expect(model.candidatesLoadState.failureMessage != nil)
        #expect(model.actionError == nil)
    }

    @Test("Sammlungen: Kandidaten laden erfolgreich, Zustand geladen")
    func candidateLoadSucceeds() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let collection = try TransactionCollection(
            name: "Reise", systemIconName: "tag",
            startDate: Date(timeIntervalSince1970: 1_780_000_000),
            endDateExclusive: Date(timeIntervalSince1970: 1_780_500_000),
            accountIDs: [account.id]
        )
        try await dependencies.transactionCollectionRepository.upsert([collection])
        let model = PocketsModel(dependencies: dependencies)
        await model.load()
        model.selectedCollectionID = collection.id
        #expect(model.candidatesLoadState == .idle)

        await model.loadCandidates()

        #expect(model.candidatesLoadState == .loaded)
        #expect(model.candidatesScreenState == .empty)
        #expect(model.actionError == nil)
    }

    // MARK: - Analyse: eine Sheet-Quelle

    @Test("Analyse: Kategorie-Sheet trägt alle Daten, ohne festen Zeitraum gibt es keins")
    func analyticsCategorySheetPayload() throws {
        let interval = DateInterval(start: Date(timeIntervalSince1970: 1_780_000_000), duration: 86_400 * 30)
        let scope = AnalyticsScope(
            rangeTitle: "Test",
            query: TransactionQuery(dateInterval: interval),
            accountNames: [],
            categoryNames: [],
            source: nil
        )
        let categoryID = UUID()
        let item = CategoryTotal(categoryID: categoryID, name: "Lebensmittel", amount: 120)

        let sheet = try #require(AnalyticsSheet.makeCategoryDetail(
            for: item,
            categoryIDs: [categoryID, nil],
            scope: scope,
            currency: .eur
        ))
        guard case .categoryDetail(let detail) = sheet else {
            Issue.record("Erwartet: Kategorie-Sheet")
            return
        }
        #expect(detail.categoryIDs == [categoryID, nil])
        #expect(detail.name == "Lebensmittel")
        #expect(detail.interval == interval)
        #expect(detail.currency == .eur)
        #expect(detail.scope == scope)
        #expect(sheet.id == "category-\(item.id)")

        let unbounded = AnalyticsScope(
            rangeTitle: "Alle",
            query: TransactionQuery(),
            accountNames: [],
            categoryNames: [],
            source: nil
        )
        #expect(AnalyticsSheet.makeCategoryDetail(for: item, categoryIDs: [categoryID], scope: unbounded, currency: .eur) == nil)
    }

    @Test("Analyse: Sheet-Kennungen sind je Fall eindeutig und stabil")
    func analyticsSheetIdentity() {
        let scope = AnalyticsScope(
            rangeTitle: "Test",
            query: TransactionQuery(),
            accountNames: [],
            categoryNames: [],
            source: nil
        )
        #expect(AnalyticsSheet.filters.id == "filters")
        #expect(AnalyticsSheet.merchantDetail(name: "REWE", scope: scope).id == "merchant-REWE")
        #expect(AnalyticsSheet.merchantDetail(name: "REWE", scope: scope).id
            == AnalyticsSheet.merchantDetail(name: "REWE", scope: scope).id)
        #expect(AnalyticsSheet.merchantDetail(name: "REWE", scope: scope).id
            != AnalyticsSheet.merchantDetail(name: "Aldi", scope: scope).id)
    }

    // MARK: - Split: Ladefehler vs. Eingabefehler

    @Test("Split: Eingabefehler ist kein Ladefehler, Laden endet geladen")
    func splitValidationIsSeparateFromLoad() async throws {
        let dependencies = try makeDependencies()
        let transaction = Transaction(
            accountID: UUID(), source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -50, currency: .eur), bookedAt: Date(), rawDescription: "Einkauf"
        )
        try await dependencies.transactionRepository.upsert([transaction])
        let model = TransactionSplitEditorModel(parent: transaction, dependencies: dependencies)
        #expect(model.loadState == .idle)
        #expect(!model.canSave)

        await model.load()
        #expect(model.loadState == .loaded)
        let lineID = try #require(model.lines.first?.id)

        model.setAmountText("abc", for: lineID)
        #expect(model.validationMessage != nil)
        #expect(model.actionError == nil)
        #expect(model.loadState == .loaded)
        #expect(ScreenState(load: model.loadState, hasContent: !model.lines.isEmpty) == .content)
    }

    // MARK: - Hilfen

    private static func replacingTransactionRepository(
        of dependencies: AppDependencies,
        with repository: TransactionRepository
    ) -> AppDependencies {
        AppDependencies(
            transactionRepository: repository,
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
            baseCurrency: .eur,
            notificationScheduler: dependencies.notificationScheduler
        )
    }
}

/// Liest normal, nur Seiten (Kandidaten-Suche) schlagen fehl.
private struct PageFailingTransactionRepository: TransactionRepository {
    struct PageFailed: Error {}

    let base: TransactionRepository

    func transactionPage(matching query: TransactionQuery, sort: TransactionSortOrder, offset: Int, limit: Int) async throws -> TransactionPage {
        throw PageFailed()
    }

    func transactions(matching query: TransactionQuery) async throws -> [Transaction] {
        try await base.transactions(matching: query)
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

    func deleteAllDemoTransactions() async throws {
        try await base.deleteAllDemoTransactions()
    }

    func deleteAll() async throws {
        try await base.deleteAll()
    }
}
