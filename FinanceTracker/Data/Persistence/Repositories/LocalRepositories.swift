import Foundation
import SwiftData

final class LocalTransactionRepository: TransactionRepository {
    private let persistence: PersistenceModelActor
    private let modelContainer: ModelContainer

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
        self.modelContainer = modelContainer
    }

    func userAnnotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] {
        guard !transactionIDs.isEmpty else { return [] }
        return try await persistence.loadTransactionAnnotations(transactionIDs: transactionIDs)
    }

    func transactionPage(
        matching query: TransactionQuery,
        sort: TransactionSortOrder,
        offset: Int,
        limit: Int
    ) async throws -> TransactionPage {
        let foldedNeedle = query.searchText
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .trimmingCharacters(in: .whitespaces)

        // WP21: Sort-Case → Store-Deskriptoren (DB-seitige globale Sortierung).
        let merchantSort: Bool? = {
            switch sort {
            case .merchantAscending: true
            case .merchantDescending: false
            default: nil
            }
        }()
        let amountSort: Bool? = {
            switch sort {
            case .amountAscending: true
            case .amountDescending: false
            default: nil
            }
        }()

        // WP20 (§138): Signpost für den Transaction-Page-Hot-Path
        // (Search/Paging), nur Name/Dauer, keine Nutzdaten.
        return try await PerfSignpost.measure("TransactionSearch") {
            try await persistence.loadTransactionPage(
                intervalStart: query.dateInterval?.start,
                intervalEnd: query.dateInterval?.end,
                searchText: foldedNeedle,
                accountIDs: query.accountIDs,
                sourceRaws: Set(query.sources.map(\.rawValue)),
                statusRaws: Set(query.statuses.map(\.rawValue)),
                categoryIDs: query.categoryIDs,
                tagIDs: query.tagIDs,
                tagMatchMode: query.tagMatchMode,
                merchantSort: merchantSort,
                amountSort: amountSort,
                ascending: sort == .dateAscending,
                offset: offset,
                limit: limit
            )
        }
    }

    func recentTransactions(limit: Int) async throws -> [Transaction] {
        try await persistence.loadRecentTransactions(limit: limit)
    }

    func transactions(matching query: TransactionQuery) async throws -> [Transaction] {
        // WP19/WP9: Tag-Pushdown über die Join-Tabelle (ANY=Union,
        // ALL=Intersection), dann in-memory Intersect (Korrektheitsnetz).
        let taggedIDs: Set<UUID>? = query.tagIDs.isEmpty
            ? nil
            : (try await persistence.loadTransactionIDs(tagIDs: query.tagIDs, mode: query.tagMatchMode))
        if let taggedIDs, taggedIDs.isEmpty {
            return []
        }

        if let interval = query.dateInterval {
            // Query-Pushdown (Roadmap #179): Datum, Konten und Quelle werden
            // in der DB gefiltert; matches() hält die Ergebnis-Korrektheit.
            let sourceRaw: String? = query.sources.count == 1 ? query.sources.first?.rawValue : nil
            let fetched: [Transaction]
            if query.accountIDs.isEmpty {
                if let sourceRaw {
                    fetched = try await persistence.loadTransactionsBySource(
                        intervalStart: interval.start,
                        intervalEnd: interval.end,
                        sourceRaw: sourceRaw
                    )
                } else {
                    fetched = try await loadTransactionsInParallel(interval: interval)
                }
            } else if query.accountIDs.count == 1, let singleAccountID = query.accountIDs.first {
                fetched = try await persistence.loadTransactionsByAccount(
                    intervalStart: interval.start,
                    intervalEnd: interval.end,
                    accountID: singleAccountID,
                    sourceRaw: sourceRaw
                )
            } else if let sourceRaw {
                fetched = try await persistence.loadTransactionsByAccountsAndSource(
                    intervalStart: interval.start,
                    intervalEnd: interval.end,
                    accountIDs: query.accountIDs,
                    sourceRaw: sourceRaw
                )
            } else {
                fetched = try await persistence.loadTransactionsByAccounts(
                    intervalStart: interval.start,
                    intervalEnd: interval.end,
                    accountIDs: query.accountIDs
                )
            }
            let scoped = taggedIDs.map { ids in fetched.filter { ids.contains($0.id) } } ?? fetched
            return try await matchingCategories(scoped, query: query)
        }

        // Ohne Zeitraum, aber mit Konten: nur deren Zeilen laden (Import
        // fragt so den Kontobestand ab; vorher wurde alles hydratisiert).
        let all = query.accountIDs.isEmpty
            ? try await persistence.loadAllTransactions()
            : try await persistence.loadTransactions(accountIDs: query.accountIDs)
        let scoped = taggedIDs.map { ids in all.filter { ids.contains($0.id) } } ?? all
        var refinement = query
        refinement.categoryIDs = []
        return refinement.refining(try await matchingCategories(scoped, query: query))
    }

    private func matchingCategories(_ transactions: [Transaction], query: TransactionQuery) async throws -> [Transaction] {
        var remainingQuery = query
        remainingQuery.categoryIDs = []
        let candidates = transactions.filter(remainingQuery.matches)
        guard !query.categoryIDs.isEmpty else { return candidates }
        let lines = try await persistence.loadSplitLines(parentTransactionIDs: Set(candidates.map(\.id)))
        let selectedIDs = Set(TransactionCategoryScope.projectingAmounts(
            transactions: candidates, splitLines: lines, categoryIDs: query.categoryIDs
        ).map(\.id))
        // Repositories return original facts; amount projection belongs to analytics.
        return candidates.filter { selectedIDs.contains($0.id) }
    }

    func transactions(accountID: UUID, source: TransactionSource) async throws -> [Transaction] {
        try await persistence.loadTransactions(accountID: accountID, sourceRaw: source.rawValue)
    }

    func reconciliationCandidates(
        accountID: UUID,
        window: DateInterval?,
        externalIDs: Set<String>,
        statuses: Set<TransactionStatus>
    ) async throws -> [Transaction] {
        try await persistence.loadReconciliationCandidates(
            accountID: accountID,
            window: window,
            externalIDs: Array(externalIDs),
            statusRaws: statuses.map(\.rawValue)
        )
    }

    func transactions(
        accountID: UUID,
        source: TransactionSource,
        uncategorizedOrIn categoryIDs: Set<Category.ID>
    ) async throws -> [Transaction] {
        try await persistence.loadTransactions(
            accountID: accountID,
            sourceRaw: source.rawValue,
            uncategorizedOrIn: Array(categoryIDs)
        )
    }

    /// WP13/WP14 (§98): Leichte Review-Projection, propertiesToFetch-Pfad.
    func reviewCandidateTransactions() async throws -> [Transaction] {
        var all: [Transaction] = []
        for try await slice in lightTransactionSlices() { all += slice }
        return all
    }

    /// Große Bestände: SwiftData legt jede Zeile als Objekt an (rund 9 KB je
    /// Zeile) und gibt den Speicher danach nicht ans System zurück. Deshalb
    /// in Scheiben von etwa `lightRowSliceSize` Zeilen nach Buchungsdatum
    /// lesen, je Scheibe ein eigener, kurzlebiger Actor (eigene
    /// Verbindung), höchstens `lightRowConcurrency` gleichzeitig: Das
    /// begrenzt die Speicherspitze und nutzt mehrere Kerne. Jede Zeile liegt
    /// in genau einer Scheibe; die äußeren Scheiben sind offen, damit auch
    /// eine zwischendurch gespeicherte Zeile dabei ist.
    func lightTransactionSlices() -> AsyncThrowingStream<[Transaction], Error> {
        let persistence = persistence
        let container = modelContainer
        let sliceSize = Self.lightRowSliceSize
        let concurrency = Self.lightRowConcurrency
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let count = try await persistence.countTransactions()
                    if count < sliceSize * 2 {
                        continuation.yield(try await persistence.loadReviewCandidateTransactions())
                    } else {
                        let slices = try await persistence.lightRowSlices(sliceSize: sliceSize)
                        // Scheiben in fester Reihenfolge weitergeben, egal welche
                        // zuerst fertig ist: Gleichstände (etwa gleich hohe
                        // Händler) ordnen sich sonst bei jedem Laden anders.
                        try await withThrowingTaskGroup(of: (Int, [Transaction]).self) { group in
                            var pending = Array(slices.enumerated())[...]
                            func startNext() {
                                guard let (index, slice) = pending.popFirst() else { return }
                                group.addTask {
                                    (index, try await PersistenceModelActor(modelContainer: container)
                                        .loadReviewCandidateTransactions(slice: slice))
                                }
                            }
                            for _ in 0..<concurrency { startNext() }
                            var finished: [Int: [Transaction]] = [:]
                            var nextIndex = 0
                            for try await (index, part) in group {
                                finished[index] = part
                                while let ready = finished.removeValue(forKey: nextIndex) {
                                    continuation.yield(ready)
                                    nextIndex += 1
                                }
                                startNext()
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Zeitraum-Abfragen (Übersicht: sechs Monate Verlauf) legen jede Zeile
    /// vollständig an, rund 30 µs je Zeile. Ab `parallelIntervalThreshold`
    /// Zeilen den Zeitraum in gleich lange Teile zerlegen und parallel auf
    /// eigenen Actors lesen; die Teile `[a, b)` ergeben genau den Zeitraum.
    private func loadTransactionsInParallel(interval: DateInterval) async throws -> [Transaction] {
        let count = try await persistence.countTransactions(intervalStart: interval.start, intervalEnd: interval.end)
        guard count >= Self.parallelIntervalThreshold else {
            return try await persistence.loadTransactions(intervalStart: interval.start, intervalEnd: interval.end)
        }
        let parts = Self.lightRowConcurrency
        let bounds: [Date] = (0...parts).map { index in
            index == parts ? interval.end : interval.start.addingTimeInterval(interval.duration * Double(index) / Double(parts))
        }
        let container = modelContainer
        // Teile in fester Reihenfolge zusammensetzen (siehe
        // `lightTransactionSlices`): sonst wechseln Gleichstände ihre Reihenfolge.
        let finishedParts = try await withThrowingTaskGroup(of: (Int, [Transaction]).self) { group in
            for index in 0..<parts {
                let start = bounds[index], end = bounds[index + 1]
                group.addTask {
                    (index, try await PersistenceModelActor(modelContainer: container)
                        .loadTransactions(intervalStart: start, intervalEnd: end))
                }
            }
            var byIndex: [Int: [Transaction]] = [:]
            for try await (index, part) in group { byIndex[index] = part }
            return byIndex
        }
        var all: [Transaction] = []
        all.reserveCapacity(count)
        for index in 0..<parts { all += finishedParts[index] ?? [] }
        return all
    }

    static let parallelIntervalThreshold = 2_000
    static let lightRowSliceSize = 2_500
    static let lightRowConcurrency = 4

    func transactions(ids: Set<UUID>) async throws -> [Transaction] {
        try await persistence.loadTransactions(ids: ids)
    }

    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule],
        assignableCategoryIDs: Set<Category.ID>
    ) async throws -> Set<UUID> {
        try await persistence.assignCategoriesToUncategorized(
            matching: rules,
            assignableCategoryIDs: assignableCategoryIDs
        )
    }

    func accountMovementRows() async throws -> [AccountMovementRow] {
        try await persistence.loadAccountMovementRows()
    }

    func transaction(id: UUID) async throws -> Transaction? {
        try await persistence.loadTransaction(id: id)
    }

    func upsert(_ transactions: [Transaction]) async throws {
        try await persistence.upsertTransactions(transactions)
    }

    func deleteTransactions(importBatchID: UUID) async throws {
        try await persistence.deleteTransactions(importBatchID: importBatchID)
    }

    func deleteTransactions(ids: Set<UUID>) async throws {
        try await persistence.deleteTransactions(ids: ids)
    }

    func purgeOrphanedDependents() async throws -> Int {
        // Mit der Reparatur beim Start: fehlende Sortierdaten nachtragen.
        let backfilled = try await persistence.backfillMissingSortDates()
        let orphaned = try await persistence.purgeOrphanedTransactionDependents()
        return try await persistence.repairDanglingReferences() + orphaned + backfilled
    }

    func count() async throws -> Int {
        try await persistence.countTransactions()
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTransactions()
    }

    func deleteAllDemoTransactions() async throws {
        try await persistence.deleteAllDemoTransactions()
    }
}

final class LocalTransactionAnnotationRepository: TransactionAnnotationRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func annotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] {
        try await persistence.loadTransactionAnnotations(transactionIDs: transactionIDs)
    }

    func annotation(transactionID: UUID) async throws -> TransactionAnnotation? {
        try await persistence.loadTransactionAnnotation(transactionID: transactionID)
    }

    func upsert(_ annotations: [TransactionAnnotation]) async throws {
        try await persistence.upsertTransactionAnnotations(annotations)
    }

    func delete(transactionID: UUID) async throws {
        try await persistence.deleteTransactionAnnotation(transactionID: transactionID)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTransactionAnnotations()
    }
}

final class LocalTransactionCollectionRepository: TransactionCollectionRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func collections() async throws -> [TransactionCollection] {
        try await persistence.loadTransactionCollections().sorted {
            $0.createdAt == $1.createdAt
                ? $0.id.uuidString < $1.id.uuidString
                : $0.createdAt < $1.createdAt
        }
    }

    func collection(id: UUID) async throws -> TransactionCollection? {
        try await persistence.loadTransactionCollection(id: id)
    }

    func upsert(_ collections: [TransactionCollection]) async throws {
        try await persistence.upsertTransactionCollections(collections)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteTransactionCollection(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTransactionCollections()
    }
}

final class LocalTransactionCollectionOverrideRepository: TransactionCollectionOverrideRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func overrides(collectionID: UUID) async throws -> [TransactionCollectionOverride] {
        try await persistence.loadTransactionCollectionOverrides(collectionID: collectionID)
    }

    func allOverrides() async throws -> [TransactionCollectionOverride] {
        try await persistence.loadAllTransactionCollectionOverrides()
    }

    func override(
        collectionID: UUID,
        transactionID: UUID
    ) async throws -> TransactionCollectionOverride? {
        try await persistence.loadTransactionCollectionOverride(
            collectionID: collectionID,
            transactionID: transactionID
        )
    }

    func upsert(_ overrides: [TransactionCollectionOverride]) async throws {
        try await persistence.upsertTransactionCollectionOverrides(overrides)
    }

    func delete(collectionID: UUID, transactionID: UUID) async throws {
        try await persistence.deleteTransactionCollectionOverride(
            collectionID: collectionID,
            transactionID: transactionID
        )
    }

    func deleteAll(collectionID: UUID) async throws {
        try await persistence.deleteTransactionCollectionOverrides(collectionID: collectionID)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTransactionCollectionOverrides()
    }
}

final class LocalAccountRepository: AccountRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func accounts() async throws -> [Account] {
        let all = try await persistence.loadAccounts()
        return all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func account(id: UUID) async throws -> Account? {
        try await persistence.loadAccount(id: id)
    }

    func account(providerAccountID: String, connectionID: UUID) async throws -> Account? {
        try await persistence.loadAccount(providerAccountID: providerAccountID, connectionID: connectionID)
    }

    func upsert(_ accounts: [Account]) async throws {
        try await persistence.upsertAccounts(accounts)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllAccounts()
    }

    func deleteAccountWithTransactions(id: UUID) async throws {
        try await persistence.deleteAccountWithTransactions(accountID: id)
    }

    func deleteAllDemoAccounts() async throws {
        try await persistence.deleteAllDemoAccounts()
    }

    func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws {
        try await persistence.saveReportedBalance(balance, accountID: accountID)
    }
}

final class LocalCategoryRepository: CategoryRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func categories() async throws -> [Category] {
        let all = try await persistence.loadCategories()
        return all.sorted {
            if let aParent = $0.parentID, let bParent = $1.parentID {
                return aParent.uuidString < bParent.uuidString
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func category(id: UUID) async throws -> Category? {
        try await persistence.loadCategory(id: id)
    }

    func usageCounts() async throws -> [UUID: Int] {
        try await persistence.loadCategoryUsageCounts()
    }

    func upsert(_ categories: [Category]) async throws {
        try await persistence.upsertCategories(categories)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllCategories()
    }

    func delete(id: UUID, reassignTo newCategoryID: UUID?) async throws {
        try await persistence.deleteCategory(id: id, reassignTo: newCategoryID)
    }

}

final class LocalMerchantRepository: MerchantRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func merchants() async throws -> [Merchant] {
        let all = try await persistence.loadMerchants()
        return all.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func merchant(id: UUID) async throws -> Merchant? {
        try await persistence.loadMerchant(id: id)
    }

    func upsert(_ merchants: [Merchant]) async throws {
        try await persistence.upsertMerchants(merchants)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllMerchants()
    }

    func deleteIfUnreferenced(id: UUID) async throws -> Bool {
        try await persistence.deleteMerchantIfUnreferenced(id: id)
    }
}

final class LocalCategoryRuleRepository: CategoryRuleRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func rules() async throws -> [CategoryRule] {
        try await persistence.loadRules()
    }

    func rule(id: UUID) async throws -> CategoryRule? {
        try await persistence.loadRule(id: id)
    }

    func upsert(_ rules: [CategoryRule]) async throws {
        try await persistence.upsertRules(rules)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteRule(id: id)
    }
}

final class LocalImportBatchRepository: ImportBatchRepository {
    private let persistence: PersistenceModelActor

    #if DEBUG
    private let failureInjector = CommitFailureInjector()
    #endif

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    #if DEBUG
    func _testInjectCommitFailure(_ error: any Error) {
        failureInjector.set(error)
    }
    #endif

    func batches() async throws -> [ImportBatch] {
        let all = try await persistence.loadImportBatches()
        return all.sorted { $0.completedAt > $1.completedAt }
    }

    func latestBatch() async throws -> ImportBatch? {
        try await persistence.loadLatestImportBatch()
    }

    func batch(id: UUID) async throws -> ImportBatch? {
        try await persistence.loadImportBatches().first { $0.id == id }
    }

    func upsert(_ batches: [ImportBatch]) async throws {
        try await persistence.upsertImportBatches(batches)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteImportBatch(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllImportBatches()
    }

    func commitImport(batch: ImportBatch, inserts: [Transaction], updates: [Transaction]) async throws {
        #if DEBUG
        if let injected = failureInjector.current {
            throw injected
        }
        #endif
        // Rückgängig-Daten vorab prüfen: nicht kodierbar → Import scheitert
        // sichtbar, statt einen nicht rückgängig machbaren Batch zu speichern.
        try SDImportBatchEntity.validateMutations(of: batch)
        try await persistence.commitImportBatch(batch: batch, inserts: inserts, updates: updates)
    }

    func rollbackImportBatch(id: UUID) async throws {
        try await persistence.rollbackImportBatch(id: id)
    }
}


#if DEBUG
final class CommitFailureInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    func set(_ newError: any Error) {
        lock.lock()
        defer { lock.unlock() }
        error = newError
    }

    var current: (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}
#endif


final class LocalConnectionRepository: ConnectionRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func connections() async throws -> [Connection] {
        let all = try await persistence.loadConnections()
        return all.sorted { $0.createdAt < $1.createdAt }
    }

    func connection(id: UUID) async throws -> Connection? {
        try await persistence.loadConnection(id: id)
    }

    func connection(providerConnectionID: String) async throws -> Connection? {
        try await persistence.loadConnection(providerConnectionID: providerConnectionID)
    }

    func upsert(_ connections: [Connection]) async throws {
        try await persistence.upsertConnections(connections)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteConnection(id: id)
    }

    func disconnect(id: UUID) async throws {
        try await persistence.disconnectConnection(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllConnections()
    }
}


final class LocalBudgetRepository: BudgetRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func budgets() async throws -> [Budget] {
        try await persistence.loadBudgets()
    }

    func budget(id: UUID) async throws -> Budget? {
        try await persistence.loadBudget(id: id)
    }

    func upsert(_ budgets: [Budget]) async throws {
        try await persistence.upsertBudgets(budgets)
        // Roadmap #99: Gültigen Betrag für den aktuellen Monat historisieren
        // (idempotent: der Eintrag wird bei erneuter Änderung im selben
        // Monat überschrieben; vergangene Monate bleiben unverändert).
        let calendar = Calendar.current
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
        for budget in budgets {
            try await upsertAmountHistory(BudgetAmountHistory(
                budgetID: budget.id,
                periodStart: monthStart,
                amount: budget.amount,
                currency: budget.currency
            ))
        }
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteBudget2(id: id)
        try await persistence.deleteBudget(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllBudgets()
    }

    func amountHistory(budgetID: UUID?) async throws -> [BudgetAmountHistory] {
        try await persistence.loadBudgetAmountHistory(budgetID: budgetID)
    }

    func upsertAmountHistory(_ entry: BudgetAmountHistory) async throws {
        try await persistence.upsertBudgetAmountHistory(entry)
    }

    func deleteAmountHistory(id: UUID) async throws {
        try await persistence.deleteBudgetAmountHistory(id: id)
    }

    func mergeRemoteAmountHistory(_ entry: BudgetAmountHistory, remoteContentWins: Bool) async throws {
        try await persistence.mergeRemoteBudgetAmountHistory(entry, remoteContentWins: remoteContentWins)
    }
}

/// Data-interne Fähigkeit für den Sync: einzelne Historieneinträge löschen.
/// Bewusst nicht im Domain-Protokoll `BudgetRepository`, weil nur das
/// Einspielen entfernter Löschungen sie braucht.
protocol BudgetAmountHistoryDeleting: Sendable {
    func deleteAmountHistory(id: UUID) async throws
}

/// Data-interne Fähigkeit für den Sync: einen empfangenen Historieneintrag
/// geräteübergreifend deterministisch mit dem lokalen Eintrag derselben
/// `(budgetID, periodStart)` zusammenführen (siehe
/// `PersistenceModelActor.mergeRemoteBudgetAmountHistory`).
protocol BudgetAmountHistorySyncMerging: Sendable {
    func mergeRemoteAmountHistory(_ entry: BudgetAmountHistory, remoteContentWins: Bool) async throws
}

extension LocalBudgetRepository: BudgetAmountHistoryDeleting, BudgetAmountHistorySyncMerging {}


final class LocalTransactionSplitRepository: TransactionSplitRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func allSplitLines() async throws -> [TransactionSplitLine] {
        try await persistence.loadAllSplitLines()
    }

    func splitLines(parentTransactionID: UUID) async throws -> [TransactionSplitLine] {
        try await persistence.loadSplitLines(parentTransactionID: parentTransactionID)
    }

    func splitLines(parentTransactionIDs: Set<UUID>) async throws -> [TransactionSplitLine] {
        try await persistence.loadSplitLines(parentTransactionIDs: parentTransactionIDs)
    }

    func upsert(_ lines: [TransactionSplitLine]) async throws {
        try await persistence.upsertSplitLines(lines)
    }

    func replaceAll(parentTransactionID: UUID, with lines: [TransactionSplitLine]) async throws {
        try await persistence.replaceSplitLines(parentTransactionID: parentTransactionID, with: lines)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllSplitLines()
    }

    func deleteAll(parentTransactionID: UUID) async throws {
        try await persistence.deleteSplitLines(parentTransactionID: parentTransactionID)
    }
}

final class LocalSharedExpenseShareRepository: SharedExpenseShareRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func allShares() async throws -> [SharedExpenseShare] {
        try await persistence.loadAllSharedExpenseShares()
    }

    func shares(transactionID: UUID) async throws -> [SharedExpenseShare] {
        try await persistence.loadSharedExpenseShares(transactionID: transactionID)
    }

    func shares(transactionIDs: Set<UUID>) async throws -> [SharedExpenseShare] {
        try await persistence.loadSharedExpenseShares(transactionIDs: transactionIDs)
    }

    func share(id: UUID) async throws -> SharedExpenseShare? {
        try await persistence.loadSharedExpenseShare(id: id)
    }

    func upsert(_ shares: [SharedExpenseShare]) async throws {
        try await persistence.upsertSharedExpenseShares(shares)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteSharedExpenseShare(id: id)
    }

    func deleteAll(transactionID: UUID) async throws {
        try await persistence.deleteSharedExpenseShares(transactionID: transactionID)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllSharedExpenseShares()
    }
}

final class LocalRecurringCommitmentRepository: RecurringCommitmentRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func commitments() async throws -> [RecurringCommitment] {
        try await persistence.loadRecurringCommitments()
            .sorted { $0.nextExpectedDate ?? .distantFuture < $1.nextExpectedDate ?? .distantFuture }
    }

    func commitment(id: UUID) async throws -> RecurringCommitment? {
        try await persistence.loadRecurringCommitment(id: id)
    }

    func upsert(_ commitments: [RecurringCommitment]) async throws {
        try await persistence.upsertRecurringCommitments(commitments)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteRecurringCommitment(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllRecurringCommitments()
    }

    func occurrences(commitmentID: UUID) async throws -> [RecurringOccurrence] {
        try await persistence.loadRecurringOccurrences(commitmentID: commitmentID)
    }

    func allOccurrences() async throws -> [RecurringOccurrence] {
        try await persistence.loadAllRecurringOccurrences()
    }

    func addOccurrence(_ occurrence: RecurringOccurrence) async throws {
        try await persistence.addRecurringOccurrence(occurrence)
    }

    func removeOccurrence(id: UUID) async throws {
        try await persistence.deleteRecurringOccurrence(id: id)
    }
}

final class LocalTransactionAttachmentRepository: TransactionAttachmentRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func attachments(transactionID: UUID) async throws -> [TransactionAttachment] {
        try await persistence.loadTransactionAttachments(transactionID: transactionID)
    }

    func allAttachments() async throws -> [TransactionAttachment] {
        try await persistence.loadAllTransactionAttachments()
    }

    func add(_ attachment: TransactionAttachment) async throws {
        try await persistence.addTransactionAttachment(attachment)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteTransactionAttachment(id: id)
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTransactionAttachments()
    }
}

final class LocalTagRepository: TagRepository {
    private let persistence: PersistenceModelActor

    init(modelContainer: ModelContainer) {
        self.persistence = PersistenceModelActor(modelContainer: modelContainer)
    }

    func tags() async throws -> [Tag] {
        let all = try await persistence.loadTags()
        return all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func upsert(_ tags: [Tag]) async throws {
        try await persistence.upsertTags(tags)
    }

    func delete(id: UUID) async throws {
        try await persistence.deleteTag(id: id)
    }

    func usageCounts() async throws -> [UUID: Int] {
        // WP19: Einmaliger Backfill der Join-Rows für Bestände, dann Pushdown.
        try await persistence.ensureTagJoinBackfill()
        return try await persistence.loadTagUsageCounts()
    }

    func deleteAll() async throws {
        try await persistence.deleteAllTags()
    }
}
