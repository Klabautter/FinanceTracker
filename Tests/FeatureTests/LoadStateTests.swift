import Foundation
import Testing

@testable import FinanceTracker

/// AGENTS #37: Ladezustand als ein Wert, Aktionsfehler getrennt davon.
@MainActor
@Suite("LoadState")
struct LoadStateTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("ScreenState: Inhalt gewinnt immer, sonst Fehler vor Laden vor leer")
    func screenStateResolution() {
        #expect(ScreenState(load: .idle, hasContent: false) == .loading)
        #expect(ScreenState(load: .loading, hasContent: false) == .loading)
        #expect(ScreenState(load: .failed("x"), hasContent: false) == .failed("x"))
        #expect(ScreenState(load: .loaded, hasContent: false) == .empty)
        // Daten werden nie von Spinner oder Fehlerseite verdeckt.
        #expect(ScreenState(load: .loading, hasContent: true) == .content)
        #expect(ScreenState(load: .failed("x"), hasContent: true) == .content)
        #expect(LoadState.failed("x").failureMessage == "x")
        #expect(LoadState.loaded.failureMessage == nil)
        #expect(LoadState.loading.isLoading)
    }

    @Test("Kategorien: ein Eingabefehler ist kein Ladefehler und verdeckt den Leerzustand nicht")
    func categoriesValidationErrorIsAnActionError() async throws {
        let dependencies = try makeDependencies()
        let model = CategoriesModel(dependencies: dependencies)
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(ScreenState(load: model.loadState, hasContent: !model.groups.isEmpty) == .empty)

        await model.createCategory(name: "   ", icon: "tag", color: .blue, parentID: nil)

        #expect(model.actionError == "Bitte einen Namen eingeben.")
        #expect(model.loadState == .loaded)
        #expect(ScreenState(load: model.loadState, hasContent: !model.groups.isEmpty) == .empty)
        model.dismissActionError()
        #expect(model.actionError == nil)
    }

    @Test("Gruppenausgaben: Eingabefehler bleibt Eingabefehler, Laden bleibt geladen")
    func groupExpenseValidationKeepsLoadState() async throws {
        let dependencies = try makeDependencies()
        let transaction = Transaction(
            accountID: UUID(), source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -90, currency: .eur), bookedAt: Date(), rawDescription: "Abendessen"
        )
        try await dependencies.transactionRepository.upsert([transaction])
        let model = GroupExpenseSectionModel(transaction: transaction, dependencies: dependencies)
        await model.load()

        let ok = await model.addShare(paidBy: "Alex", owedBy: "Alex", amountText: "10", currency: .eur)

        #expect(!ok)
        #expect(model.actionError != nil)
        #expect(model.loadState == .loaded)
        #expect(ScreenState(load: model.loadState, hasContent: !model.shares.isEmpty) == .empty)
    }

    @Test("Sammlungen: ein abgebrochenes Laden der Kandidaten lässt keinen Spinner stehen")
    func cancelledCandidateLoadResetsFlag() async throws {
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

        let task = Task { await model.loadCandidates() }
        task.cancel()
        await task.value

        #expect(!model.isLoadingCandidates)
    }

    @Test("Analyse: ein abgebrochenes Laden lässt keinen Spinner stehen")
    func cancelledAnalyticsLoadResetsFlag() async throws {
        let dependencies = try makeDependencies()
        let model = AnalyticsModel(dependencies: dependencies)

        let task = Task { await model.load() }
        task.cancel()
        await task.value

        #expect(!model.isLoading)
    }
}

/// Hält Lesezugriffe NACH dem Lesen an: Das laufende Laden kennt nur den
/// alten Stand, während der Test Daten ändert.
private struct GatedAnnotationRepository: TransactionAnnotationRepository {
    let base: any TransactionAnnotationRepository
    let gate: GatedTransactionRepository.Gate

    func annotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] {
        let result = try await base.annotations(transactionIDs: transactionIDs)
        await gate.wait()
        return result
    }
    func annotation(transactionID: UUID) async throws -> TransactionAnnotation? {
        try await base.annotation(transactionID: transactionID)
    }
    func upsert(_ annotations: [TransactionAnnotation]) async throws { try await base.upsert(annotations) }
    func delete(transactionID: UUID) async throws { try await base.delete(transactionID: transactionID) }
    func deleteAll() async throws { try await base.deleteAll() }
}

private struct GatedAccountRepository: AccountRepository {
    let base: any AccountRepository
    let gate: GatedTransactionRepository.Gate

    func accounts() async throws -> [Account] {
        let result = try await base.accounts()
        await gate.wait()
        return result
    }
    func account(id: UUID) async throws -> Account? { try await base.account(id: id) }
    func account(providerAccountID: String, connectionID: UUID) async throws -> Account? {
        try await base.account(providerAccountID: providerAccountID, connectionID: connectionID)
    }
    func upsert(_ accounts: [Account]) async throws { try await base.upsert(accounts) }
    func deleteAll() async throws { try await base.deleteAll() }
    func deleteAccountWithTransactions(id: UUID) async throws { try await base.deleteAccountWithTransactions(id: id) }
    func deleteAllDemoAccounts() async throws { try await base.deleteAllDemoAccounts() }
    func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws {
        try await base.saveReportedBalance(balance, accountID: accountID)
    }
}

private struct GatedCategoryRepository: CategoryRepository {
    let base: any CategoryRepository
    let gate: GatedTransactionRepository.Gate

    func categories() async throws -> [FinanceTracker.Category] {
        let result = try await base.categories()
        await gate.wait()
        return result
    }
    func category(id: UUID) async throws -> FinanceTracker.Category? { try await base.category(id: id) }
    func upsert(_ categories: [FinanceTracker.Category]) async throws { try await base.upsert(categories) }
    func deleteAll() async throws { try await base.deleteAll() }
    func usageCounts() async throws -> [UUID: Int] { try await base.usageCounts() }
    func delete(id: UUID, reassignTo newCategoryID: UUID?) async throws {
        try await base.delete(id: id, reassignTo: newCategoryID)
    }
}

/// Ein Anstoß während eines laufenden Ladens darf nicht verloren gehen:
/// `ReloadWhenVisible` hält die neue Revision danach für geladen. Das gilt
/// auch, wenn der Task des ersten Ladens inzwischen abgebrochen ist.
@MainActor
@Suite("Nachladen während des Ladens")
struct FollowUpReloadTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)

    private func makeDependencies(
        annotationGate: GatedTransactionRepository.Gate? = nil,
        accountGate: GatedTransactionRepository.Gate? = nil,
        categoryGate: GatedTransactionRepository.Gate? = nil
    ) throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        let base = AppDependencies.make(container: store.container, baseCurrency: .eur)
        return AppDependencies(
            transactionRepository: base.transactionRepository,
            transactionAnnotationRepository: annotationGate.map {
                GatedAnnotationRepository(base: base.transactionAnnotationRepository, gate: $0)
            } ?? base.transactionAnnotationRepository,
            transactionCollectionRepository: base.transactionCollectionRepository,
            transactionCollectionOverrideRepository: base.transactionCollectionOverrideRepository,
            accountRepository: accountGate.map {
                GatedAccountRepository(base: base.accountRepository, gate: $0)
            } ?? base.accountRepository,
            categoryRepository: categoryGate.map {
                GatedCategoryRepository(base: base.categoryRepository, gate: $0)
            } ?? base.categoryRepository,
            merchantRepository: base.merchantRepository,
            ruleRepository: base.ruleRepository,
            importBatchRepository: base.importBatchRepository,
            connectionRepository: base.connectionRepository,
            budgetRepository: base.budgetRepository,
            tagRepository: base.tagRepository,
            transactionSplitRepository: base.transactionSplitRepository,
            sharedExpenseShareRepository: base.sharedExpenseShareRepository,
            recurringCommitmentRepository: base.recurringCommitmentRepository,
            transactionAttachmentRepository: base.transactionAttachmentRepository,
            bankProviderFactory: base.bankProviderFactory,
            importProviders: base.importProviders,
            changeTracker: base.changeTracker,
            baseCurrency: .eur,
            notificationScheduler: base.notificationScheduler
        )
    }

    private func purchase(_ amount: Decimal, on date: Date = Date(), categoryID: UUID? = nil) -> Transaction {
        Transaction(
            accountID: account.id, source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -amount, currency: .eur), bookedAt: date,
            rawDescription: "Laden", rawMerchantName: "Laden", categoryID: categoryID
        )
    }

    /// Startet das Laden, ändert währenddessen Daten, stößt erneut an und
    /// bricht auf Wunsch den ersten Task ab.
    private func reloadDuringLoad(
        gate: GatedTransactionRepository.Gate,
        cancelFirst: Bool,
        load: @escaping @MainActor () async -> Void,
        change: () async throws -> Void
    ) async throws {
        let first = Task { await load() }
        await gate.untilSomeoneWaits()
        try await change()
        if cancelFirst { first.cancel() }
        await load()
        gate.open()
        await first.value
    }

    @Test("Konten laden nach", arguments: [false, true])
    func accounts(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(accountGate: gate)
        try await dependencies.accountRepository.upsert([account])
        let model = AccountsModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: model.load) {
            try await dependencies.accountRepository.upsert([
                Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
            ])
        }

        #expect(model.accounts.count == 2)
        #expect(model.loadState == .loaded)
    }

    @Test("Budgets laden nach", arguments: [false, true])
    func budgets(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(annotationGate: gate)
        let food = Category(name: "Essen", systemIconName: "cart")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([food])
        try await dependencies.transactionRepository.upsert([purchase(5, categoryID: food.id)])
        try await dependencies.budgetRepository.upsert([Budget(name: "A", amount: 10, categoryIDs: [food.id])])
        let model = BudgetsModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: model.load) {
            try await dependencies.budgetRepository.upsert([Budget(name: "B", amount: 20, categoryIDs: [food.id])])
        }

        #expect(Set(model.progresses.map(\.budget.name)) == ["A", "B"])
        #expect(model.loadState == .loaded)
        #expect(!model.fxIsLoading)
    }

    @Test("Sammlungen laden nach", arguments: [false, true])
    func pockets(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(accountGate: gate)
        try await dependencies.accountRepository.upsert([account])
        let model = PocketsModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: { await model.load() }) {
            try await dependencies.accountRepository.upsert([
                Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
            ])
            try await dependencies.transactionCollectionRepository.upsert([try TransactionCollection(
                name: "Reise", systemIconName: "tag",
                startDate: Date(timeIntervalSince1970: 1_780_000_000),
                endDateExclusive: Date(timeIntervalSince1970: 1_780_500_000),
                accountIDs: [account.id]
            )])
        }

        #expect(model.accounts.count == 2)
        #expect(model.items.map(\.collection.name) == ["Reise"])
        #expect(model.loadState == .loaded)
    }

    @Test("Kategorien laden nach", arguments: [false, true])
    func categories(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(categoryGate: gate)
        try await dependencies.categoryRepository.upsert([Category(name: "Essen", systemIconName: "cart")])
        let model = CategoriesModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: model.load) {
            try await dependencies.categoryRepository.upsert([Category(name: "Wohnen", systemIconName: "house")])
        }

        #expect(Set(model.categoryNamesByID.values) == ["Essen", "Wohnen"])
        #expect(model.loadState == .loaded)
    }

    @Test("Zahlungspläne laden nach", arguments: [false, true])
    func recurring(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(annotationGate: gate)
        let model = FixkostenModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: model.load) {
            try await dependencies.recurringCommitmentRepository.upsert([RecurringCommitment(
                name: "Strom", direction: .expense, cadence: .monthly, amountPolicy: .fixed,
                expectedAmount: 80, currency: .eur, nextExpectedDate: Date(), status: .active
            )])
        }

        #expect(model.commitments.map(\.name) == ["Strom"])
        #expect(model.loadState == .loaded)
    }

    @Test("Prüfliste lädt nach", arguments: [false, true])
    func reviewQueue(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(annotationGate: gate)
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.transactionRepository.upsert([purchase(5)])
        let model = ReviewQueueModel(dependencies: dependencies)

        try await reloadDuringLoad(gate: gate, cancelFirst: cancelFirst, load: model.reloadIfNeeded) {
            try await dependencies.transactionRepository.upsert([purchase(7)])
            dependencies.changeTracker.markChanged()
        }

        #expect(model.entries.count == 2)
        #expect(model.loadedRevision == model.dataRevision)
        #expect(model.loadState == .loaded)
    }

    @Test("Plan: neue Daten während des Ladens laden nach", arguments: [false, true])
    func planDuringLoad(cancelFirst: Bool) async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(annotationGate: gate)
        let now = Date()
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.transactionRepository.upsert([purchase(5, on: now)])
        let model = DashboardModel(dependencies: dependencies, now: { now })

        let first = Task { await model.load() }
        await gate.untilSomeoneWaits()
        try await dependencies.transactionRepository.upsert([purchase(7, on: now)])
        dependencies.changeTracker.markChanged()
        if cancelFirst { first.cancel() }
        await model.refreshPlanIfNeeded()
        gate.open()
        await first.value

        #expect(model.plan?.spent == 12)
        #expect(model.loadGeneration == 2)
        #expect(model.loadState == .loaded)
    }

    @Test("Plan: reicht das laufende Laden, folgt kein zweites")
    func planDoesNotLoadTwice() async throws {
        let gate = GatedTransactionRepository.Gate()
        let dependencies = try makeDependencies(annotationGate: gate)
        let now = Date()
        let model = DashboardModel(dependencies: dependencies, now: { now })

        let first = Task { await model.load() }
        await gate.untilSomeoneWaits()
        await model.refreshPlanIfNeeded()
        gate.open()
        await first.value
        await model.refreshPlanIfNeeded()

        #expect(model.loadGeneration == 1)
    }

    @Test("Plan: ein neuer Kalendertag im selben Monat aktualisiert die Resttage genau einmal")
    func planRefreshesOnNewDay() async throws {
        let dependencies = try makeDependencies()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let clock = Clock(try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 9))))
        let model = DashboardModel(dependencies: dependencies, calendar: calendar, now: { clock.now })
        await model.load()
        #expect(model.plan?.daysRemaining == 17)

        clock.now = clock.now.addingTimeInterval(10 * 3600)
        await model.refreshPlanIfNeeded()
        #expect(model.loadGeneration == 1)

        clock.now = clock.now.addingTimeInterval(14 * 3600)
        await model.refreshPlanIfNeeded()
        #expect(model.plan?.daysRemaining == 16)
        await model.refreshPlanIfNeeded()
        #expect(model.loadGeneration == 2)
    }

    @Test("Fehlerseite: Der erste Satz wird zur Überschrift, der Rest zur Erklärung")
    func errorStateText() {
        func text(_ message: String) -> ErrorStateText { ErrorStateText(message: message, fallbackTitle: "Allgemein") }

        #expect(text("Budgets konnten nicht geladen werden.").title == "Budgets konnten nicht geladen werden")
        #expect(text("Budgets konnten nicht geladen werden.").detail == nil)
        let two = text("Die Bank antwortet nicht. Versuche es später erneut.")
        #expect(two.title == "Die Bank antwortet nicht")
        #expect(two.detail == "Versuche es später erneut.")
        // Abkürzungen beenden keinen Satz.
        #expect(text("Ein Feld fehlt, z. B. Betrag oder Datum. Prüfe die Datei.").title == "Ein Feld fehlt, z. B. Betrag oder Datum")
        // Ohne kurzen ersten Satz bleibt die Meldung ganz.
        let long = String(repeating: "lang ", count: 30) + "Ende."
        #expect(text(long).title == "Allgemein")
        #expect(text(long).detail == long)
        #expect(text("").title == "Allgemein")
        #expect(text("").detail == nil)
    }
}
