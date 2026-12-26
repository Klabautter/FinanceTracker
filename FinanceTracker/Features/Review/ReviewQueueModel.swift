import Foundation

/// Ein Review-Fall entspricht genau einer Transaktion. Der Domain-Builder
/// liefert bewusst einen Eintrag pro Grund; für den Workspace werden diese
/// Gründe zusammengeführt, damit dieselbe Buchung nicht mehrfach erscheint.
struct ReviewQueueEntry: Identifiable, Hashable, Sendable {
    enum PrimaryAction: Sendable, Equatable {
        case categorize
        case confirmTransfer
        case complete
    }

    let transaction: Transaction
    let reasons: [ReviewItem.Reason]
    let linkedTransactionID: UUID?

    var id: Transaction.ID { transaction.id }

    var primaryAction: PrimaryAction {
        if reasons.contains(.possibleTransfer), linkedTransactionID != nil {
            return .confirmTransfer
        }
        if reasons.contains(.uncategorized) {
            return .categorize
        }
        return .complete
    }
}

@MainActor
@Observable
final class ReviewQueueModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryAdvisor & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasUndoService

    enum CategoryAssignmentScope: Sendable {
        case transactionOnly
        case merchant
    }

    private let dependencies: Dependencies
    private let effectiveTransactionResolver = EffectiveTransactionResolver()
    private let suggestionService = CategorySuggestionService()
    private let loader = CoalescedLoader()

    private(set) var items: [ReviewItem] = [] {
        didSet {
            cachedEntries = nil
            similarCountCache.removeAll()
        }
    }
    /// Gruppierte, sortierte Einträge: einmal je Änderung von `items` statt
    /// bei jedem Zugriff (die View fragt pro Zeile mehrfach).
    @ObservationIgnored private var cachedEntries: [ReviewQueueEntry]?
    @ObservationIgnored private var similarCountCache: [ReviewQueueEntry.ID: Int] = [:]
    private(set) var categories: [Category] = []
    private(set) var accountsByID: [UUID: Account] = [:]
    /// Verlauf-Vorschläge pro offener Transaktions-ID (Händler-Modus aus
    /// kategorisierten Buchungen, gleiche Lernregel-Semantik wie der
    /// Merkregel-Pfad: was der Vorschlag verspricht, hält die Regel).
    private(set) var suggestions: [Transaction.ID: CategorySuggestion] = [:]
    /// Läuft gerade die Vorschlagssuche über das Sprachmodell des Geräts?
    private(set) var isAdvising = false
    /// Antworten des Modells je Händler (auch „kein Vorschlag"), damit jeder
    /// Name nur einmal gefragt wird; die Liste lädt nach jeder Zuordnung neu.
    private var adviceByMerchantKey: [String: MerchantCategoryAdvice?] = [:]

    /// Vorschlag des Sprachmodells für eine noch nicht vorhandene Kategorie.
    struct NewCategoryProposal: Equatable, Sendable {
        let name: String
        let parentID: Category.ID?
    }

    /// Offene Ausgaben, für die das Modell eine neue Kategorie vorschlägt.
    /// Gleiche Vorschläge verschiedener Händler tragen denselben Namen, damit
    /// aus „Versicherung“ und „Versicherungen“ nicht zwei Kategorien werden.
    private(set) var newCategoryProposals: [Transaction.ID: NewCategoryProposal] = [:]
    private var adviceTask: Task<Void, Never>?
    private var adviceRunID: UUID?
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?
    var isLoading: Bool { loadState.isLoading }
    private(set) var processingTransactionIDs: Set<Transaction.ID> = []

    /// Neue Kategorie direkt beim Zuordnen anlegen (optional vorbelegt, z. B.
    /// mit einem Vorschlag des Sprachmodells).
    struct CategoryCreationRequest: Identifiable {
        let id = UUID()
        let entry: ReviewQueueEntry
        let scope: CategoryAssignmentScope
        var suggestedName: String?
        var suggestedParentID: Category.ID?
    }

    /// Die neue Kategorie gilt nur für diese Buchung, außer der Nutzer wählt
    /// ausdrücklich `.merchant`.
    func requestCategoryCreation(
        for entry: ReviewQueueEntry,
        suggestedName: String? = nil,
        suggestedParentID: Category.ID? = nil,
        scope: CategoryAssignmentScope = .transactionOnly
    ) -> CategoryCreationRequest {
        CategoryCreationRequest(
            entry: entry,
            scope: safeScope(scope, for: entry),
            suggestedName: suggestedName,
            suggestedParentID: suggestedParentID
        )
    }

    func categoryCreated(_ category: Category, for request: CategoryCreationRequest) async {
        if let fetched = try? await dependencies.categoryRepository.categories() {
            categories = fetched.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        await assignCategory(request.entry.transaction, categoryID: category.id, scope: request.scope)
        // Andere Händler mit demselben Vorschlag bekommen jetzt die angelegte
        // Kategorie vorgeschlagen.
        applyCachedAdvice()
    }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - Nachladen bei Datenänderungen

    /// Revision, deren Stand die Liste zeigt (`nil` = noch nie geladen).
    private(set) var loadedRevision: Int?

    var dataRevision: Int { dependencies.changeTracker.revision }

    /// Lädt beim ersten Anzeigen und nach jeder fremden Datenänderung
    /// (Bankabruf, Bearbeitung in der Liste, ⌘Z). Vorhandene Einträge
    /// bleiben dabei sichtbar (AGENTS #37, `ScreenState`). Eigene Aktionen
    /// sind schon im Speicher nachgezogen und lösen kein Laden aus.
    func reloadIfNeeded() async {
        guard loadedRevision != dataRevision else { return }
        await load()
    }

    /// Eigene Änderung melden: Übersicht und Analyse laden nach, die
    /// Prüfliste selbst nur, wenn sie ohnehin veraltet war.
    private func markLocallyChanged() {
        let wasCurrent = loadedRevision == dataRevision
        dependencies.changeTracker.markChanged()
        if wasCurrent { loadedRevision = dataRevision }
    }

    func load() async {
        await loader.run(loadOnce) { loadState = $0 }
    }

    private func loadOnce() async -> String? {
        let revision = dataRevision
        var failure: String?
        defer { if failure == nil { loadedRevision = revision } }

        do {
            async let candidatesTask = dependencies.transactionRepository.reviewCandidateTransactions()
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let accountsTask = dependencies.accountRepository.accounts()
            async let historyTask = dependencies.transactionRepository.recentTransactions(limit: 2000)

            // Leichte Projection statt voller Transaktionen und global: Auch
            // ältere offene Fälle sind erreichbar, wie beim Dashboard-Count.
            let candidates = try await resolveAnnotations(for: try await candidatesTask)
            let fetchedCategories = try await categoriesTask
            let fetchedAccounts = try await accountsTask
            let converter = await dependencies.fxRateProvider.converter()

            items = ReviewQueueBuilder().buildItems(
                transactions: candidates,
                baseCurrency: dependencies.baseCurrency,
                accountCurrencies: Dictionary(uniqueKeysWithValues: fetchedAccounts.map { ($0.id, $0.currency) }),
                converter: converter
            )
            categories = fetchedCategories.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            accountsByID = Dictionary(uniqueKeysWithValues: fetchedAccounts.map { ($0.id, $0) })

            // Verlauf-Vorschläge sind Kür (best-effort): Schlägt der
            // Verlauf-Load fehl, bleibt die Queue ohne Vorschläge nutzbar.
            let history: [Transaction]
            do {
                history = try await historyTask
            } catch {
                history = []
            }
            let openUncategorized = items
                .filter { $0.reason == .uncategorized }
                .map(\.transaction)
            suggestions = suggestionService.suggestions(
                uncategorized: openUncategorized,
                history: history,
                categories: fetchedCategories
            )
            startAdvising()
        } catch {
            failure = String(localized: "Die Prüfliste konnte nicht geladen werden.")
        }
        return failure
    }

    // MARK: - Vorschläge aus dem Händlernamen (Sprachmodell des Geräts)

    /// Höchstens so viele Händler pro Durchlauf fragen.
    private static let adviceBatchLimit = 200

    private func adviceKey(for transaction: Transaction) -> String {
        CategoryRuleEngine.normalizedKey(transaction.effectiveMerchantName)
    }

    /// Offene Ausgaben ohne Kategorie und ohne Verlauf-Vorschlag.
    private var adviceTargets: [Transaction] {
        items
            .filter { $0.reason == .uncategorized }
            .map(\.transaction)
            .filter { $0.amount.isNegative && suggestions[$0.id]?.origin != .history }
    }

    private func applyCachedAdvice() {
        let assignable = assignableCategories
        let assignableIDs = Set(assignable.map(\.id))
        var canonicalNames: [String: String] = [:]
        newCategoryProposals = [:]
        for transaction in adviceTargets {
            guard let cached = adviceByMerchantKey[adviceKey(for: transaction)], let advice = cached else { continue }
            switch advice {
            case .existing(let categoryID):
                guard assignableIDs.contains(categoryID) else { continue }
                suggestions[transaction.id] = CategorySuggestion(categoryID: categoryID, origin: .deviceModel)
            case .newCategory(let name, let parentID):
                // Inzwischen angelegt (z. B. für einen anderen Händler)? Dann
                // ist es ein ganz normaler Vorschlag.
                if let existing = NewCategoryProposalPolicy.existingMatch(for: name, in: assignable) {
                    suggestions[transaction.id] = CategorySuggestion(categoryID: existing.id, origin: .deviceModel)
                    continue
                }
                let key = NewCategoryProposalPolicy.key(name)
                let canonical = canonicalNames[key] ?? name
                canonicalNames[key] = canonical
                newCategoryProposals[transaction.id] = NewCategoryProposal(name: canonical, parentID: parentID)
            }
        }
    }

    func newCategoryProposal(for entry: ReviewQueueEntry) -> NewCategoryProposal? {
        guard suggestions[entry.id] == nil else { return nil }
        return newCategoryProposals[entry.id]
    }

    /// Fragt das Modell nacheinander für jeden noch unbekannten Händler und
    /// blendet Vorschläge ein, sobald sie da sind. Ohne Modell passiert nichts.
    private func startAdvising() {
        adviceTask?.cancel()
        guard let advisor = dependencies.categoryAdvisor, advisor.isAvailable else {
            isAdvising = false
            return
        }
        applyCachedAdvice()

        var seen = Set<String>()
        let pending = adviceTargets
            .map { (key: adviceKey(for: $0), name: $0.effectiveMerchantName) }
            .filter { !$0.key.isEmpty && adviceByMerchantKey[$0.key] == nil && seen.insert($0.key).inserted }
            .prefix(Self.adviceBatchLimit)
        guard !pending.isEmpty else {
            isAdvising = false
            return
        }

        // Umbuchungen, Einkünfte und Geldanlage sind keine Alltagsausgaben.
        let excluded: Set<Category.ID> = [Category.transfers.id, Category.income.id, Category.investments.id]
        let candidates = assignableCategories.filter { !excluded.contains($0.id) }
        // Neue Kategorien nur unter Gruppen, die schon Unterkategorien haben,
        // eine einzelne Kategorie wie „Gesundheit“ würde sonst zur Gruppe und
        // wäre selbst nicht mehr zuweisbar.
        let assignableParentIDs = Set(assignableCategories.compactMap(\.parentID))
        let parents = categories
            .filter { $0.parentID == nil && assignableParentIDs.contains($0.id) && !excluded.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        isAdvising = true
        let runID = UUID()
        adviceRunID = runID
        adviceTask = Task { [weak self] in
            // Auch ein abgebrochener Lauf endet sichtbar; ein neuerer Lauf
            // verwaltet das Flag selbst.
            defer { if let self, self.adviceRunID == runID { self.isAdvising = false } }
            for entry in pending {
                let advice = await advisor.adviseCategory(
                    merchantName: entry.name,
                    isIncome: false,
                    candidates: candidates,
                    parents: parents
                )
                guard !Task.isCancelled, let self else { return }
                self.adviceByMerchantKey[entry.key] = .some(advice)
                self.applyCachedAdvice()
            }
        }
    }

    var assignableCategories: [Category] {
        CategoryHierarchy().assignableCategories(in: categories)
    }

    var entries: [ReviewQueueEntry] {
        if let cachedEntries { return cachedEntries }
        let computed = computeEntries()
        cachedEntries = computed
        return computed
    }

    private func computeEntries() -> [ReviewQueueEntry] {
        let grouped = Dictionary(grouping: items, by: { $0.transaction.id })
        return grouped.values.compactMap { transactionItems in
            guard let first = transactionItems.first else { return nil }
            let reasons = ReviewItem.Reason.allCases.filter { reason in
                transactionItems.contains { $0.reason == reason }
            }
            return ReviewQueueEntry(
                transaction: first.transaction,
                reasons: reasons,
                linkedTransactionID: transactionItems.compactMap(\.linkedTransactionID).first
            )
        }
        .sorted { lhs, rhs in
            if lhs.primaryAction.sortPriority != rhs.primaryAction.sortPriority {
                return lhs.primaryAction.sortPriority < rhs.primaryAction.sortPriority
            }
            if lhs.primaryAction == .categorize {
                let lhsKey = merchantGroupingKey(for: lhs.transaction)
                let rhsKey = merchantGroupingKey(for: rhs.transaction)
                if lhsKey != rhsKey { return lhsKey < rhsKey }
            }
            return lhs.transaction.displayDate > rhs.transaction.displayDate
        }
    }

    func entries(for action: ReviewQueueEntry.PrimaryAction) -> [ReviewQueueEntry] {
        entries.filter { $0.primaryAction == action }
    }

    /// Zählt ausschließlich offene, unkategorisierte Fälle, die von exakt
    /// derselben Merkregel erfasst würden. Damit verspricht die UI keine
    /// heuristische Ähnlichkeit, die der persistierte Regelpfad nicht hält.
    func similarUncategorizedCount(for entry: ReviewQueueEntry) -> Int {
        if let cached = similarCountCache[entry.id] { return cached }
        let count = matchingUncategorizedTransactionIDs(for: entry.transaction).count
        similarCountCache[entry.id] = count
        return count
    }

    func isProcessing(_ entry: ReviewQueueEntry) -> Bool {
        processingTransactionIDs.contains(entry.id)
    }

    func canRememberMerchant(for entry: ReviewQueueEntry) -> Bool {
        CategoryRule.makeFromCorrection(
            transaction: entry.transaction,
            categoryID: UUID(),
            existingRules: []
        ) != nil
    }

    func accountName(for transaction: Transaction) -> String {
        accountsByID[transaction.accountID]?.name ?? String(localized: "Unbekanntes Konto")
    }

    func categoryName(for transaction: Transaction) -> String? {
        category(for: transaction)?.name
    }

    func category(for transaction: Transaction) -> Category? {
        transaction.categoryID.flatMap { id in categories.first { $0.id == id } }
    }

    /// Kategorisieren-Einträge mit Verlauf-Vorschlag (für Bulk-Übernahme).
    var suggestedCategorizeEntries: [ReviewQueueEntry] {
        entries(for: .categorize).filter { suggestions[$0.id] != nil }
    }

    /// Sammel-Übernahme nur für Vorschläge aus dem eigenen Verlauf. Was das
    /// Sprachmodell aus dem Namen liest, kann danebenliegen, das bestätigt
    /// der Nutzer einzeln.
    var bulkAcceptableEntries: [ReviewQueueEntry] {
        suggestedCategorizeEntries.filter { suggestions[$0.id]?.origin == .history }
    }

    func suggestionCategory(for entry: ReviewQueueEntry) -> Category? {
        guard let suggestion = suggestions[entry.id],
              let category = categories.first(where: { $0.id == suggestion.categoryID }) else {
            return nil
        }
        return category
    }

    /// Schließt den Hinweis zur letzten fehlgeschlagenen Aktion.
    func dismissActionError() {
        actionError = nil
    }

    /// 1-Klick: Vorschlag übernehmen. Gilt ohne weitere Angabe nur für diese
    /// Buchung; eine Händler-Regel entsteht ausschließlich mit dem
    /// ausdrücklichen Scope `.merchant`.
    func acceptSuggestion(_ entry: ReviewQueueEntry, scope: CategoryAssignmentScope = .transactionOnly) async {
        guard let suggestion = suggestions[entry.id] else { return }
        await assignCategory(
            entry.transaction,
            categoryID: suggestion.categoryID,
            scope: safeScope(scope, for: entry)
        )
    }

    /// Ohne sichere Merkregel gilt die Auswahl nur für die einzelne Buchung.
    private func safeScope(_ scope: CategoryAssignmentScope, for entry: ReviewQueueEntry) -> CategoryAssignmentScope {
        scope == .merchant && canRememberMerchant(for: entry) ? .merchant : .transactionOnly
    }

    /// Läuft gerade „Alle Vorschläge übernehmen“?
    private(set) var isAcceptingAllSuggestions = false

    /// Bulk: alle Verlauf-Vorschläge übernehmen, als EIN Undo-Schritt.
    /// Standardmäßig bekommt jede Buchung genau ihren eigenen Vorschlag, ohne
    /// Händler-Regel. Mit `.merchant` entstehen zusätzlich die Regeln.
    func acceptAllSuggestions(scope: CategoryAssignmentScope = .transactionOnly) async {
        guard !isAcceptingAllSuggestions else { return }
        isAcceptingAllSuggestions = true
        defer { isAcceptingAllSuggestions = false }

        // Vorschläge festhalten: Ein Nachladen während des Speicherns darf
        // nicht ändern, was der Nutzer bestätigt hat.
        let accepted = bulkAcceptableEntries.compactMap { entry in
            suggestions[entry.id].map { (entry: entry, categoryID: $0.categoryID) }
        }
        let undoChange: ReviewUndoChange
        switch scope {
        case .transactionOnly:
            undoChange = await assignSuggestedTransactions(
                Dictionary(accepted.map { ($0.entry.id, $0.categoryID) }, uniquingKeysWith: { first, _ in first })
            )
        case .merchant:
            undoChange = await assignSuggestedMerchants(accepted)
        }
        registerUndo(undoChange, name: String(localized: "Alle Vorschläge übernehmen"))
    }

    /// Schreibt alle Einzelzuordnungen in einem Vorgang (ganz oder gar nicht).
    private func assignSuggestedTransactions(_ suggested: [Transaction.ID: Category.ID]) async -> ReviewUndoChange {
        let targets = suggested.filter { !processingTransactionIDs.contains($0.key) }
        guard !targets.isEmpty else { return ReviewUndoChange() }
        let operationIDs = Set(targets.keys)
        processingTransactionIDs.formUnion(operationIDs)
        defer { processingTransactionIDs.subtract(operationIDs) }

        let hierarchy = CategoryHierarchy()
        let allowed = Set(hierarchy.assignableCategories(in: categories).map(\.id))
        guard targets.values.allSatisfy(allowed.contains) else {
            actionError = String(localized: "Diese Kategorie kann Transaktionen nicht direkt zugewiesen werden.")
            return ReviewUndoChange()
        }
        do {
            // Vollständige Buchungen laden (leichte Projection nie
            // zurückschreiben). Inzwischen anders zugeordnete bleiben.
            let now = Date()
            let updates = try await dependencies.transactionRepository.transactions(ids: operationIDs)
                .compactMap { stored -> Transaction? in
                    guard stored.categoryID == nil, let categoryID = targets[stored.id] else { return nil }
                    var updated = stored
                    updated.categoryID = categoryID
                    updated.updatedAt = now
                    return updated
                }
            if !updates.isEmpty {
                try await dependencies.transactionRepository.upsert(updates)
                let updatedIDs = Set(updates.map(\.id))
                applyAssignedCategories(targets.filter { updatedIDs.contains($0.key) })
                markLocallyChanged()
            }
            actionError = nil
            if updates.count < targets.count {
                // Die Liste war veraltet: Bestand neu lesen.
                await load()
            }
            return ReviewUndoChange(categories: updates.map {
                .init(transactionID: $0.id, previous: nil, updated: $0.categoryID)
            })
        } catch {
            actionError = String(localized: "Die Kategorie konnte nicht gespeichert werden.")
            return ReviewUndoChange()
        }
    }

    /// Jeder Händler wird genau einmal angefasst: Nach der Zuweisung verlieren
    /// Geschwister ihren `.uncategorized`-Grund und werden übersprungen.
    private func assignSuggestedMerchants(
        _ accepted: [(entry: ReviewQueueEntry, categoryID: Category.ID)]
    ) async -> ReviewUndoChange {
        var undoChange = ReviewUndoChange()
        var firstError: String?
        for (entry, categoryID) in accepted {
            let stillOpen = items.contains {
                $0.transaction.id == entry.id && $0.reason == .uncategorized
            }
            guard stillOpen else { continue }
            actionError = nil
            undoChange.append(await performAssignment(
                entry.transaction,
                categoryID: categoryID,
                scope: safeScope(.merchant, for: entry)
            ))
            firstError = firstError ?? actionError
        }
        // Ein späterer Erfolg verdeckt einen früheren Fehler nicht.
        if let firstError { actionError = firstError }
        return undoChange
    }

    /// Zieht gespeicherte Kategorien in der offenen Liste nach.
    private func applyAssignedCategories(_ assigned: [Transaction.ID: Category.ID]) {
        items = items.compactMap { existingItem in
            guard let categoryID = assigned[existingItem.transaction.id] else { return existingItem }
            guard existingItem.reason != .uncategorized else { return nil }
            var transaction = existingItem.transaction
            transaction.categoryID = categoryID
            return ReviewItem(
                transaction: transaction,
                reason: existingItem.reason,
                linkedTransactionID: existingItem.linkedTransactionID
            )
        }
    }

    // MARK: - Undo (AGENTS #31)

    /// Der Verlauf hält nur diese Kennung fest, nicht die ganze Prüfliste.
    private final class ReviewSession {}
    private let session = ReviewSession()
    private var isUndoingReview = false

    /// Nur wenn der oberste Schritt des gemeinsamen Verlaufs aus dieser
    /// Prüflistensitzung stammt und gerade nichts gespeichert wird.
    var canUndoReview: Bool {
        !isUndoingReview && !isAcceptingAllSuggestions && processingTransactionIDs.isEmpty
            && dependencies.undoService.canUndo(for: session)
    }

    /// Nimmt den letzten Schritt dieser Prüflistensitzung zurück, nie eine
    /// fremde Aktion. Liste und Zähler sind danach aktuell.
    func undoReview() async {
        guard canUndoReview else { return }
        isUndoingReview = true
        defer { isUndoingReview = false }
        actionError = nil
        await dependencies.undoService.undo()
        await reloadIfNeeded()
    }

    /// Legt einen Schritt im gemeinsamen Verlauf der App ab. Der Schritt
    /// schreibt direkt über die Repositories und braucht dieses Model nicht:
    /// ⌘Z wirkt auch, nachdem die Prüfliste geschlossen wurde. Ist sie noch
    /// offen, lädt sie über die neue Datenrevision nach.
    private func registerUndo(_ change: ReviewUndoChange, name: String) {
        guard !change.isEmpty else { return }
        let dependencies = self.dependencies
        dependencies.undoService.register(
            name: name,
            owner: session,
            revert: { [weak self] in
                do {
                    try await change.revert(using: dependencies)
                } catch {
                    self?.actionError = String(localized: "Rückgängig konnte nicht angewendet werden.")
                }
            },
            apply: { [weak self] in
                do {
                    try await change.apply(using: dependencies)
                } catch {
                    self?.actionError = String(localized: "Änderung konnte nicht gespeichert werden.")
                }
            }
        )
    }

    func assignCategory(
        _ transaction: Transaction,
        categoryID: UUID,
        scope: CategoryAssignmentScope = .transactionOnly
    ) async {
        let undoChange = await performAssignment(transaction, categoryID: categoryID, scope: scope)
        registerUndo(undoChange, name: String(localized: "Kategorie"))
    }

    /// Speichert die Zuordnung und liefert genau das, was geschrieben wurde,
    /// auch wenn ein späterer Schritt fehlschlägt.
    private func performAssignment(
        _ transaction: Transaction,
        categoryID: UUID,
        scope: CategoryAssignmentScope
    ) async -> ReviewUndoChange {
        var undoChange = ReviewUndoChange()
        let operationIDs: Set<Transaction.ID>
        if scope == .merchant {
            operationIDs = matchingUncategorizedTransactionIDs(for: transaction)
        } else {
            operationIDs = [transaction.id]
        }
        guard processingTransactionIDs.isDisjoint(with: operationIDs) else { return undoChange }
        processingTransactionIDs.formUnion(operationIDs)
        defer { processingTransactionIDs.subtract(operationIDs) }
        guard CategoryHierarchy().isAssignable(categoryID, in: categories) else {
            actionError = String(localized: "Diese Kategorie kann Transaktionen nicht direkt zugewiesen werden.")
            return undoChange
        }
        do {
            // Die Buchung stammt aus der leichten Projection: vor einer
            // Mutation die vollständige Transaktion laden, damit keine
            // Felder der Persistenz verloren gehen.
            guard var updated = try await dependencies.transactionRepository.transaction(id: transaction.id) else {
                actionError = String(localized: "Die Transaktion konnte nicht geladen werden.")
                return undoChange
            }
            let previousCategoryID = updated.categoryID
            updated.categoryID = categoryID
            updated.updatedAt = Date()

            try await dependencies.transactionRepository.upsert([updated])
            var affectedIDs: Set<Transaction.ID> = [updated.id]
            undoChange.categories.append(
                .init(transactionID: updated.id, previous: previousCategoryID, updated: categoryID)
            )

            if scope == .merchant {
                let existingRules = try await dependencies.ruleRepository.rules()
                guard let rule = CategoryRule.makeFromCorrection(
                    transaction: updated,
                    categoryID: categoryID,
                    existingRules: existingRules
                ) else {
                    actionError = String(localized: "Für diesen Händler kann keine sichere Merkregel angelegt werden.")
                    applyAssignedCategories([updated.id: categoryID])
                    markLocallyChanged()
                    return undoChange
                }
                let previousRule = existingRules.first(where: { $0.id == rule.id })
                if previousRule != rule {
                    try await dependencies.ruleRepository.upsert([rule])
                    undoChange.rules.append(.init(previous: previousRule, updated: rule))
                }
                // Die Regel ordnet nur bislang unkategorisierte Buchungen zu.
                let ruleAssignedIDs = try await dependencies.transactionRepository.assignCategoriesToUncategorized(
                    matching: [rule],
                    assignableCategoryIDs: [categoryID]
                )
                undoChange.categories += ruleAssignedIDs.subtracting([updated.id]).sorted { $0.uuidString < $1.uuidString }.map {
                    .init(transactionID: $0, previous: nil, updated: categoryID)
                }
                affectedIDs.formUnion(ruleAssignedIDs)
            }

            applyAssignedCategories(Dictionary(uniqueKeysWithValues: affectedIDs.map { ($0, categoryID) }))
            actionError = nil
            markLocallyChanged()
        } catch {
            if undoChange.categories.isEmpty {
                actionError = String(localized: "Die Kategorie konnte nicht gespeichert werden.")
            } else {
                // Die Buchung ist zugeordnet, nur die Merkregel fehlt.
                applyAssignedCategories([transaction.id: categoryID])
                actionError = String(localized: "Die Regel konnte nicht gespeichert werden.")
                markLocallyChanged()
            }
        }
        return undoChange
    }

    func markReviewed(_ transaction: Transaction) async {
        guard processingTransactionIDs.insert(transaction.id).inserted else { return }
        defer { processingTransactionIDs.remove(transaction.id) }
        do {
            let previousAnnotation = try await dependencies.transactionAnnotationRepository.annotation(transactionID: transaction.id)
            var annotation = previousAnnotation ?? .legacyFallback(for: transaction)
            annotation.reviewed = true
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            registerUndo(
                ReviewUndoChange(annotations: [
                    .init(previous: previousAnnotation, updated: annotation)
                ]),
                name: String(localized: "Prüfstatus")
            )
            items.removeAll { $0.transaction.id == transaction.id }
            actionError = nil
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Der Prüfstatus konnte nicht gespeichert werden.")
        }
    }

    /// Entfernt eine nicht bestätigte Wallet-Vormerkung (z. B. nach abgelehnter
    /// Kartenzahlung) dauerhaft aus dem Konto.
    func deleteUnconfirmedPending(_ entry: ReviewQueueEntry) async {
        guard entry.transaction.isWalletShortcutPending else { return }
        guard processingTransactionIDs.insert(entry.id).inserted else { return }
        defer { processingTransactionIDs.remove(entry.id) }
        do {
            try await dependencies.transactionRepository.deleteTransactions(ids: [entry.id])
            // Endgültig und ohne eigenen Schritt: Rückgängig nähme sonst
            // stattdessen eine ältere Aktion zurück.
            dependencies.undoService.removeAll()
            items.removeAll { $0.transaction.id == entry.id }
            actionError = nil
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Die Vormerkung konnte nicht gelöscht werden.")
        }
    }

    func markAsTransfer(_ transaction: Transaction, linkedTransactionID: UUID?) async {
        let operationIDs = Set([transaction.id, linkedTransactionID].compactMap { $0 })
        guard processingTransactionIDs.isDisjoint(with: operationIDs) else { return }
        processingTransactionIDs.formUnion(operationIDs)
        defer { processingTransactionIDs.subtract(operationIDs) }
        do {
            let transfersCategory = try await dependencies.categoryRepository.categories()
                .first { $0.id == Category.transfers.id }

            // Vollständige Transaktionen laden (leichte Projection
            // nie zurückschreiben).
            guard let main = try await dependencies.transactionRepository.transaction(id: transaction.id) else {
                actionError = String(localized: "Die Transaktion konnte nicht geladen werden.")
                return
            }
            var pair = [main]
            if let linkedTransactionID,
               let linked = try await dependencies.transactionRepository.transaction(id: linkedTransactionID) {
                pair.insert(linked, at: 0)
            }
            var updates: [Transaction] = []
            var annotations: [TransactionAnnotation] = []
            var undoChange = ReviewUndoChange()
            for var updated in pair {
                let previousAnnotation = try await dependencies.transactionAnnotationRepository.annotation(transactionID: updated.id)
                var annotation = previousAnnotation ?? .legacyFallback(for: updated)
                annotation.manualKindOverride = .transfer
                annotation.reviewed = true
                annotation.updatedAt = Date()
                annotations.append(annotation)
                undoChange.annotations.append(.init(previous: previousAnnotation, updated: annotation))
                if let cat = transfersCategory {
                    undoChange.categories.append(.init(transactionID: updated.id, previous: updated.categoryID, updated: cat.id))
                    updated.categoryID = cat.id
                }
                updated.updatedAt = Date()
                updates.append(updated)
            }

            try await dependencies.transactionRepository.upsert(updates)
            try await dependencies.transactionAnnotationRepository.upsert(annotations)
            registerUndo(undoChange, name: String(localized: "Umbuchung bestätigen"))
            let affectedIDs = Set(updates.map(\.id))
            items.removeAll { affectedIDs.contains($0.transaction.id) }
            actionError = nil
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Die Umbuchung konnte nicht gespeichert werden. Die Transaktionen bleiben unverändert.")
        }
    }

    private func resolveAnnotations(for transactions: [Transaction]) async throws -> [Transaction] {
        let annotations = try await dependencies.transactionAnnotationRepository.annotations(
            transactionIDs: Set(transactions.map(\.id))
        )
        return effectiveTransactionResolver.applying(annotations: annotations, to: transactions)
    }

    private func merchantGroupingKey(for transaction: Transaction) -> String {
        if let merchantID = transaction.merchantID {
            return "0|\(merchantID.uuidString)"
        }
        return "1|\(CategoryRuleEngine.normalizedKey(transaction.effectiveMerchantName))"
    }

    private func matchingUncategorizedTransactionIDs(for transaction: Transaction) -> Set<Transaction.ID> {
        guard let rule = CategoryRule.makeFromCorrection(
            transaction: transaction,
            categoryID: UUID(),
            existingRules: []
        ) else { return [transaction.id] }

        let engine = CategoryRuleEngine()
        return Set(entries.compactMap { candidate in
            guard candidate.reasons.contains(.uncategorized),
                  engine.firstMatch(in: [rule], for: candidate.transaction) != nil else {
                return nil
            }
            return candidate.id
        })
    }
}

private extension ReviewQueueEntry.PrimaryAction {
    var sortPriority: Int {
        switch self {
        case .categorize: 0
        case .confirmTransfer: 1
        case .complete: 2
        }
    }
}
