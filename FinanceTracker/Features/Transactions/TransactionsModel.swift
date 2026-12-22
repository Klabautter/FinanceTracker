import Foundation

enum TagFilterMode: String, CaseIterable, Identifiable {
    case any
    case all

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .any: String(localized: "Eines der Tags")
        case .all: String(localized: "Alle Tags")
        }
    }
}

@MainActor
@Observable
final class TransactionsModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasCategoryRepository & HasChangeTracker & HasPreferences & HasRuleRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUndoService

    let dependencies: Dependencies
    let effectiveTransactionResolver = EffectiveTransactionResolver()

    var transactions: [Transaction] = []
    private(set) var categories: [Category] = []
    private(set) var categoriesByID: [UUID: Category] = [:]
    private(set) var accountsByID: [UUID: Account] = [:] {
        didSet {
            accountLabelsByID = Self.accountLabels(for: accountsByID)
            accountColors = AccountColors(accountIDs: accountsByID.keys)
        }
    }
    private(set) var accountColors = AccountColors()
    /// Anzeigename je Konto; gleichnamige Konten erhalten ihre Kennung als
    /// Zusatz, damit sie in der Tabelle unterscheidbar bleiben.
    private(set) var accountLabelsByID: [UUID: String] = [:]

    static func accountLabels(for accounts: [UUID: Account]) -> [UUID: String] {
        let nameCounts = Dictionary(grouping: accounts.values, by: \.name).mapValues(\.count)
        return accounts.mapValues { account in
            (nameCounts[account.name] ?? 0) > 1
                ? "\(account.name) · \(account.presentationIdentifier.replacingOccurrences(of: String(localized: "Referenz") + " ", with: ""))"
                : account.name
        }
    }
    /// Laden der Liste (AGENTS #37); Speicher-, Lösch- und Eingabefehler
    /// stehen getrennt in `actionError`.
    private(set) var loadState: LoadState = .idle
    private(set) var isLoadingPage = false
    // Setter intern: die Erweiterungen (Händler-Lernen, Sammelaktionen) in
    // eigenen Dateien schreiben sie mit (Roadmap 7.3).
    var actionError: String?
    /// Angebot, einen Händler künftig fest zuzuordnen (siehe +MerchantLearning).
    var merchantCategoryOffer: MerchantCategoryOffer?
    var isLoading: Bool { loadState.isLoading }
    private(set) var canLoadMore = false

    var searchText: String = ""
    var selectedSort: TransactionSortOrder = .dateDescending {
        didSet {
            if oldValue != selectedSort {
                syncTableFromSort()
            }
        }
    }
    var tableSortOrder: [KeyPathComparator<Transaction>] = [
        KeyPathComparator(\.displayDate, order: .reverse)
    ]
    var filterCategoryID: UUID? {
        didSet {
            if oldValue != filterCategoryID, !suppressesFilterReload {
                // An explicit category replaces the inherited category constraint.
                inheritedAnalyticsScope = nil
            }
        }
    }
    var filterTagIDs: Set<UUID> = [] {
        didSet { if oldValue != filterTagIDs { reloadAfterFilterChange() } }
    }
    /// Konto-, Zeitraum- und Statusfilter laufen wie Kategorie und Tags als
    /// Query-Pushdown, sie gelten für alle Buchungen, nicht nur für die
    /// bereits geladenen Seiten. Eine Änderung lädt die Liste neu.
    var filterAccountID: UUID? {
        didSet {
            if oldValue != filterAccountID {
                if !suppressesFilterReload { inheritedAnalyticsScope = nil }
                reloadAfterFilterChange()
            }
        }
    }
    var filterStatus: TransactionStatus? {
        didSet {
            if oldValue != filterStatus {
                if !suppressesFilterReload { inheritedAnalyticsScope = nil }
                reloadAfterFilterChange()
            }
        }
    }
    var filterPeriod: TransactionPeriodFilter = .all {
        didSet {
            if oldValue != filterPeriod {
                if !suppressesFilterReload {
                    inheritedAnalyticsScope = nil
                    monthFilter = nil
                }
                reloadAfterFilterChange()
            }
        }
    }
    /// Grenzen für `filterPeriod == .custom` (beide Tage inklusive).
    var filterCustomStart: Date = Calendar.current.date(
        from: Calendar.current.dateComponents([.year, .month], from: Date())
    ) ?? Date() {
        didSet { if oldValue != filterCustomStart, filterPeriod == .custom { reloadAfterFilterChange() } }
    }
    var filterCustomEnd: Date = Date() {
        didSet { if oldValue != filterCustomEnd, filterPeriod == .custom { reloadAfterFilterChange() } }
    }

    /// Wirksames Zeitintervall des Zeitraumfilters (`nil` = keine Grenze).
    var filterPeriodInterval: DateInterval? {
        if filterPeriod == .custom {
            return TransactionPeriodFilter.customInterval(
                from: filterCustomStart, through: filterCustomEnd, calendar: .current
            )
        }
        return filterPeriod.interval(now: Date(), calendar: .current)
    }

    /// Unterdrückt das Neuladen, solange mehrere Filter am Stück gesetzt werden.
    private var suppressesFilterReload = false

    /// Laufendes Neuladen nach einer Filteränderung (abwartbar, u. a. für Tests).
    private(set) var filterReloadTask: Task<Void, Never>?

    private func reloadAfterFilterChange() {
        guard !suppressesFilterReload else { return }
        filterReloadTask = filterChanged()
    }

    /// Konten für das Filtermenü, mit unterscheidbaren Namen.
    var filterableAccounts: [(id: UUID, label: String)] {
        accountLabelsByID
            .map { (id: $0.key, label: $0.value) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Setzt alle Listenfilter zurück und lädt genau einmal neu.
    func resetFilters() {
        suppressesFilterReload = true
        filterCategoryID = nil
        filterTagIDs = []
        filterAccountID = nil
        filterStatus = nil
        filterPeriod = .all
        suppressesFilterReload = false
        filterReloadTask = filterChanged()
    }
    /// Roadmap #16: ANY (eines der Tags) oder ALL (alle Tags).
    var tagFilterMode: TagFilterMode = .any {
        didSet { if oldValue != tagFilterMode, !filterTagIDs.isEmpty { reloadAfterFilterChange() } }
    }
    private(set) var allTags: [Tag] = []
    /// MacUX-Audit (Cashflow-Drilldown): Monatsfilter aus dem Dashboard,
    /// fließt als dateInterval in den serverseitigen Query-Pushdown.
    private(set) var inheritedAnalyticsScope: AnalyticsScope?
    var monthFilter: DateInterval?

    /// Suchvorschläge: die häufigsten Händler der geladenen Buchungen.
    var frequentMerchantNames: [String] {
        Self.frequentMerchantNames(in: transactions)
    }

    /// Kategorie, deren Farbe ein Händler trägt: die überwiegende seiner
    /// geladenen Buchungen, nach derselben Regel wie die Top-Händler.
    func merchantCategory(_ name: String) -> Category? {
        Self.merchantCategoryID(name, in: transactions).flatMap { categoriesByID[$0] }
    }

    /// Zählt Buchungen statt Beträge, damit nie Währungen addiert werden.
    nonisolated static func merchantCategoryID(_ name: String, in transactions: [Transaction]) -> UUID? {
        var counts: [UUID?: Decimal] = [:]
        for transaction in transactions where transaction.effectiveMerchantName == name {
            counts[transaction.categoryID, default: 0] += 1
        }
        return AnalyticsCalculator.dominantCategory(counts)
    }

    /// Suchvorschläge: die meistgenutzten Kategorien der geladenen Buchungen.
    var frequentCategories: [Category] {
        Self.frequentCategoryIDs(in: transactions).compactMap { categoriesByID[$0] }
    }

    nonisolated static func frequentMerchantNames(in transactions: [Transaction], limit: Int = 8) -> [String] {
        ranked(transactions.map(\.effectiveMerchantName).filter { !$0.isEmpty }, limit: limit)
    }

    nonisolated static func frequentCategoryIDs(in transactions: [Transaction], limit: Int = 8) -> [UUID] {
        ranked(transactions.compactMap(\.categoryID), limit: limit)
    }

    /// Nach Häufigkeit absteigend, bei Gleichstand in der Reihenfolge des
    /// ersten Auftretens (stabil).
    nonisolated private static func ranked<Key: Hashable>(_ keys: [Key], limit: Int) -> [Key] {
        var counts: [Key: Int] = [:]
        var firstIndex: [Key: Int] = [:]
        for (index, key) in keys.enumerated() {
            counts[key, default: 0] += 1
            if firstIndex[key] == nil { firstIndex[key] = index }
        }
        return counts.keys
            .sorted { lhs, rhs in
                let (lc, rc) = (counts[lhs] ?? 0, counts[rhs] ?? 0)
                return lc != rc ? lc > rc : (firstIndex[lhs] ?? 0) < (firstIndex[rhs] ?? 0)
            }
            .prefix(limit)
            .map { $0 }
    }

    var visibleTransactions: [Transaction] {
        guard !filterTagIDs.isEmpty else { return transactions }
        return transactions.filter { txn in
            let txnTags = Set(txn.tagIDs ?? [])
            switch tagFilterMode {
            case .any: return !txnTags.isDisjoint(with: filterTagIDs)
            case .all: return filterTagIDs.isSubset(of: txnTags)
            }
        }
    }

    /// Es gibt überhaupt keine Buchungen: Ein Laden ohne Suche und Filter
    /// kam leer zurück. Unterscheidet „keine Treffer“ von „keine Daten“.
    private(set) var hasNoTransactionsAtAll = false

    private var searchDebounceTask: Task<Void, Never>?
    private var loadGeneration = 0
    private let pageSize = 300

    /// MacUX-Perf: Revision des letzten von DIESEM Model verursachten
    /// Changes. Eigene Edits (Kategorie, Prüfstatus, Tags, Undo …) sind
    /// bereits in-memory aktualisiert, der Screen darf dafür keinen
    /// Full-Refetch mehr anstoßen (vorher: DB-Roundtrip + Tabellen-Reset
    /// pro Checkbox-Klick).
    private(set) var lastLocalRevision = 0
    /// MacUX-Perf: Erste Ladung erzwingen, danach entscheidet die
    /// Revision-Differenz (View: `.task(id: model.dataRevision)`).
    private(set) var hasLoadedData = false

    func markLocallyChanged() {
        dependencies.changeTracker.markChanged()
        lastLocalRevision = dependencies.changeTracker.revision
        // Jede erfolgreiche Änderung erledigt einen älteren Fehlerhinweis.
        actionError = nil
    }

    func dismissActionError() {
        actionError = nil
    }

    /// Ablageort der Beleg-Dateien; `nil` = Standardverzeichnis der App.
    let attachmentsBaseDirectory: URL?

    /// UI-Zustand für manuelle Buchungen: Kontextmenü und Detailbereich
    /// setzen ihn, der Screen präsentiert Formular bzw. Rückfrage.
    var transactionPendingEdit: Transaction?

    /// Neue Kategorie direkt aus einer Kategorieauswahl anlegen; danach wird
    /// sie der Buchung bzw. der Auswahl zugeordnet.
    enum CategoryCreationTarget: Identifiable {
        case transaction(Transaction)
        case selection(Set<Transaction.ID>)

        var id: String {
            switch self {
            case .transaction(let transaction): "transaction-\(transaction.id)"
            case .selection(let ids): "selection-\(ids.map(\.uuidString).sorted().joined())"
            }
        }
    }

    var categoryCreationTarget: CategoryCreationTarget?

    func categoryCreated(_ category: Category, for target: CategoryCreationTarget) async {
        await reloadCategories()
        switch target {
        case .transaction(let transaction):
            let current = self.transaction(withID: transaction.id) ?? transaction
            await assignCategory(current, to: category.id, rememberMerchant: false)
        case .selection(let ids):
            await bulkChangeCategory(category.id, for: ids)
        }
    }

    func reloadCategories() async {
        guard let fetched = try? await dependencies.categoryRepository.categories() else { return }
        categories = fetched.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        categoriesByID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
    }
    var transactionPendingDeletion: Transaction?
    /// Manuelle Buchungen einer Mehrfachauswahl, die auf die Rückfrage vor
    /// dem Löschen warten (Entf-Taste, Kontextmenü der Auswahl).
    var selectionPendingDeletion: SelectionDeletion?

    struct SelectionDeletion: Equatable {
        /// Die manuell erfassten Buchungen der Auswahl.
        let targets: [Transaction]
        /// Größe der ganzen Auswahl (auch Bankbuchungen, die bleiben).
        let selectedCount: Int
    }

    init(dependencies: Dependencies, attachmentsBaseDirectory: URL? = nil) {
        self.dependencies = dependencies
        self.attachmentsBaseDirectory = attachmentsBaseDirectory
        self.tableSortOrder = [KeyPathComparator(\.displayDate, order: .reverse)]
    }

    // MARK: - Single Transaction Context / Pinning

    /// Gesetzt von `load(transactionID:)`: Das Model zeigt genau eine
    /// Buchung (Detail-Sheet). `refresh()` lädt dann diese Buchung neu,
    /// statt sie durch die erste Listenseite zu ersetzen (sonst verschwände
    /// eine ältere Buchung nach dem Bearbeiten).
    private(set) var singleTransactionID: Transaction.ID?

    /// Buchung, die in der Liste auflösbar bleiben muss, auch wenn sie nicht
    /// auf den geladenen Seiten liegt (Deep-Link, geöffnetes iOS-Detail).
    /// `refresh()` hängt sie bei Bedarf hinter die geladenen Seiten an.
    private(set) var pinnedTransactionID: Transaction.ID?

    /// So angehängte Buchungen gehören (noch) zu keiner geladenen Seite;
    /// sie zählen beim Seiten-Offset nicht mit.
    private(set) var detachedTransactionIDs: Set<Transaction.ID> = []

    /// Deep-Link-Ziel, das gerade aufgelöst wird (Detailbereich zeigt dann
    /// einen Ladezustand statt „Keine Auswahl“).
    private(set) var focusingTransactionID: Transaction.ID?

    enum TransactionFocusResult: Equatable {
        /// Die Buchung war bereits in der sichtbaren Liste.
        case visible
        /// Suche oder Filter verdeckten sie; beides wurde zurückgesetzt.
        case revealedByClearingFilters
        /// Sie liegt hinter den geladenen Seiten und wurde einzeln geladen.
        case loadedSeparately
        /// Es gibt sie nicht (mehr).
        case notFound
        case failed
    }

    /// Hält eine Buchung auflösbar (siehe `pinnedTransactionID`).
    func pin(transactionID: Transaction.ID) {
        pinnedTransactionID = transactionID
    }

    /// Bindet die Buchung und lädt sie nach, falls ein Neuladen sie
    /// inzwischen aus der Liste genommen hat (iOS-Detail beim Wiedererscheinen).
    func keepResolvable(transactionID: Transaction.ID) async {
        pin(transactionID: transactionID)
        await attachPinnedTransactionIfNeeded()
    }

    /// In dieser Sitzung gelöschte Buchungen. Detailansichten unterscheiden
    /// damit „gelöscht“ (schließen) von „nicht geladen“.
    private(set) var deletedTransactionIDs: Set<Transaction.ID> = []

    func wasDeleted(_ id: Transaction.ID) -> Bool {
        deletedTransactionIDs.contains(id)
    }

    /// Nach dem Löschen: aus Liste und Bindung nehmen, als gelöscht merken.
    func noteDeleted(_ ids: Set<Transaction.ID>) {
        transactions.removeAll { ids.contains($0.id) }
        detachedTransactionIDs.subtract(ids)
        deletedTransactionIDs.formUnion(ids)
        if let pinned = pinnedTransactionID, ids.contains(pinned) {
            pinnedTransactionID = nil
        }
    }

    /// Rückgängig gemachtes Löschen.
    func noteRestored(_ ids: Set<Transaction.ID>) {
        deletedTransactionIDs.subtract(ids)
    }

    /// Gibt die Bindung frei, falls sie noch für diese Buchung gilt.
    func unpin(transactionID: Transaction.ID) {
        guard pinnedTransactionID == transactionID else { return }
        pinnedTransactionID = nil
    }

    /// Deep-Link auf eine Buchung (Befehlspalette): Sie muss danach über
    /// `transaction(withID:)` auflösbar und – wenn möglich – in der
    /// sichtbaren Liste sein. Verdecken Suche oder Filter sie, werden beide
    /// zurückgesetzt; liegt sie hinter den geladenen Seiten, wird sie
    /// einzeln geladen und hinten angehängt.
    @discardableResult
    func focus(transactionID id: Transaction.ID) async -> TransactionFocusResult {
        if visibleTransactions.contains(where: { $0.id == id }) {
            pin(transactionID: id)
            return .visible
        }
        focusingTransactionID = id
        defer { if focusingTransactionID == id { focusingTransactionID = nil } }
        pin(transactionID: id)

        do {
            guard try await dependencies.transactionRepository.transaction(id: id) != nil else {
                unpin(transactionID: id)
                actionError = String(localized: "Die Transaktion wurde nicht gefunden.")
                return .notFound
            }
        } catch {
            unpin(transactionID: id)
            actionError = String(localized: "Die Transaktionsdetails konnten nicht geladen werden.")
            return .failed
        }

        let clearsFilters = !isUnfiltered
        if clearsFilters {
            clearSearchAndFiltersWithoutReload()
            await refresh()
        } else if transaction(withID: id) == nil {
            await attachPinnedTransactionIfNeeded()
        }

        guard transaction(withID: id) != nil else {
            if loadState.failureMessage == nil, actionError == nil {
                actionError = String(localized: "Die Transaktionsdetails konnten nicht geladen werden.")
            }
            return .failed
        }
        if clearsFilters, !detachedTransactionIDs.contains(id) {
            return .revealedByClearingFilters
        }
        return detachedTransactionIDs.contains(id) ? .loadedSeparately : .visible
    }

    /// Suche, Listenfilter, Monats- und Analysefilter zurücksetzen, ohne
    /// dass jede einzelne Änderung neu lädt.
    private func clearSearchAndFiltersWithoutReload() {
        searchDebounceTask?.cancel()
        suppressesFilterReload = true
        searchText = ""
        monthFilter = nil
        inheritedAnalyticsScope = nil
        filterCategoryID = nil
        filterTagIDs = []
        filterAccountID = nil
        filterStatus = nil
        filterPeriod = .all
        suppressesFilterReload = false
    }

    /// Hängt die gepinnte Buchung hinter die geladenen Seiten, wenn sie dort
    /// fehlt. Eine nicht (mehr) existierende Buchung löst die Bindung.
    private func attachPinnedTransactionIfNeeded() async {
        guard let id = pinnedTransactionID, transaction(withID: id) == nil else { return }
        let generation = loadGeneration
        do {
            guard let stored = try await dependencies.transactionRepository.transaction(id: id) else {
                unpin(transactionID: id)
                return
            }
            let resolved = try await resolveAnnotations(for: [stored])
            guard generation == loadGeneration, transaction(withID: id) == nil else { return }
            transactions.append(contentsOf: resolved)
            detachedTransactionIDs.formUnion(resolved.map(\.id))
        } catch {
            actionError = String(localized: "Die Transaktionsdetails konnten nicht geladen werden.")
        }
    }

    // MARK: - Data Loading

    func refresh() async {
        if let singleTransactionID {
            await load(transactionID: singleTransactionID)
            return
        }
        let signpost = PerfSignpost.signposter.beginInterval("TransactionsRefresh")
        defer { PerfSignpost.signposter.endInterval("TransactionsRefresh", signpost) }
        searchDebounceTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        loadState = .loading
        // Ein laufendes Nachladen ist damit überholt; sein Ende würde das
        // Flag wegen der Generation nicht mehr zurücksetzen.
        isLoadingPage = false
        var failure: String?
        defer {
            if generation == loadGeneration {
                loadState = failure.map { .failed($0) } ?? .loaded
                hasLoadedData = true
            }
        }

        do {
            async let pageTask = fetchPage(offset: 0)
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let accountsTask = dependencies.accountRepository.accounts()
            async let tagsTask = dependencies.tagRepository.tags()

            let page = try await pageTask
            guard generation == loadGeneration else { return }

            transactions = try await resolveAnnotations(for: page.transactions)
            detachedTransactionIDs = []
            canLoadMore = page.hasMore
            if !transactions.isEmpty {
                hasNoTransactionsAtAll = false
            } else if isUnfiltered {
                hasNoTransactionsAtAll = true
            }

            let fetchedCategories = try await categoriesTask
            let fetchedAccounts = try await accountsTask
            allTags = (try await tagsTask).sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }

            categories = fetchedCategories.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            categoriesByID = Dictionary(
                uniqueKeysWithValues: fetchedCategories.map { ($0.id, $0) }
            )
            accountsByID = Dictionary(
                uniqueKeysWithValues: fetchedAccounts.map { ($0.id, $0) }
            )
            // Ein geöffnetes Detail bzw. Deep-Link-Ziel bleibt auflösbar,
            // auch wenn es nicht auf der ersten Seite liegt.
            await attachPinnedTransactionIfNeeded()
        } catch {
            failure = String(localized: "Die Transaktionen konnten nicht geladen werden.")
        }
    }

    /// Lädt genau eine Transaktion samt Darstellungs-Metadaten. Detail-Sheets
    /// dürfen nicht erst eine komplette Seite laden und hoffen, dass die
    /// angeklickte Transaktion darin enthalten ist.
    func load(transactionID: Transaction.ID) async {
        singleTransactionID = transactionID
        loadState = .loading
        var failure: String?
        defer {
            loadState = failure.map { .failed($0) } ?? .loaded
            hasLoadedData = true
        }

        do {
            async let transactionTask = dependencies.transactionRepository.transaction(id: transactionID)
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let accountsTask = dependencies.accountRepository.accounts()
            async let tagsTask = dependencies.tagRepository.tags()

            guard let transaction = try await transactionTask else {
                transactions = []
                failure = String(localized: "Die Transaktion wurde nicht gefunden.")
                return
            }

            transactions = try await resolveAnnotations(for: [transaction])
            let fetchedCategories = try await categoriesTask
            let fetchedAccounts = try await accountsTask
            let fetchedTags = try await tagsTask

            categories = fetchedCategories.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            categoriesByID = Dictionary(uniqueKeysWithValues: fetchedCategories.map { ($0.id, $0) })
            accountsByID = Dictionary(uniqueKeysWithValues: fetchedAccounts.map { ($0.id, $0) })
            allTags = fetchedTags.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            canLoadMore = false
        } catch {
            transactions = []
            failure = String(localized: "Die Transaktionsdetails konnten nicht geladen werden.")
        }
    }

    func loadMoreIfNeeded(for transaction: Transaction) async {
        guard canLoadMore,
              transaction.id == transactions.last?.id,
              !isLoading,
              !isLoadingPage else { return }
        await loadNextPage()
    }

    private func loadNextPage() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingPage = true
        defer {
            if generation == loadGeneration {
                isLoadingPage = false
            }
        }
        do {
            // Einzeln angehängte Buchungen gehören zu keiner Seite.
            let detachedCount = transactions.reduce(0) { detachedTransactionIDs.contains($1.id) ? $0 + 1 : $0 }
            let page = try await fetchPage(offset: transactions.count - detachedCount)
            guard generation == loadGeneration else { return }
            canLoadMore = page.hasMore
            let resolved = try await resolveAnnotations(for: page.transactions)
            guard generation == loadGeneration else { return }
            if detachedTransactionIDs.isEmpty {
                transactions.append(contentsOf: resolved)
            } else {
                // Angehängte Buchungen bleiben hinter den Seiten, bis ihre
                // eigene Seite kommt; doppelt erscheinen sie nie.
                let pageIDs = Set(resolved.map(\.id))
                let detached = transactions.filter {
                    detachedTransactionIDs.contains($0.id) && !pageIDs.contains($0.id)
                }
                transactions = transactions.filter { !detachedTransactionIDs.contains($0.id) }
                    + resolved + detached
                detachedTransactionIDs = Set(detached.map(\.id))
            }
        } catch {
            actionError = String(localized: "Weitere Transaktionen konnten nicht geladen werden.")
        }
    }

    func searchTextChanged() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    @discardableResult
    func filterChanged() -> Task<Void, Never> {
        searchDebounceTask?.cancel()
        return Task { await self.refresh() }
    }

    /// MacUX-Audit: Monatsfilter setzen (Cashflow-Klick) und zurücknehmen.
    @discardableResult
    func setMonthFilter(_ interval: DateInterval?) -> Task<Void, Never>? {
        guard monthFilter != interval || inheritedAnalyticsScope != nil else { return nil }
        inheritedAnalyticsScope = nil
        monthFilter = interval
        // Ein Monats-Drilldown ersetzt den frei gewählten Zeitraum.
        suppressesFilterReload = true
        filterPeriod = .all
        suppressesFilterReload = false
        return filterChanged()
    }

    @discardableResult
    func setAnalyticsScope(_ scope: AnalyticsScope) -> Task<Void, Never> {
        inheritedAnalyticsScope = scope
        monthFilter = scope.query.dateInterval
        searchText = ""
        suppressesFilterReload = true
        filterCategoryID = nil
        filterTagIDs = []
        filterAccountID = nil
        filterStatus = nil
        filterPeriod = .all
        suppressesFilterReload = false
        return filterChanged()
    }

    var monthFilterTitle: String? {
        guard let monthFilter else { return nil }
        return AppDateFormatter.monthYear(monthFilter.start)
    }

    /// WP21: Spaltenkopf-Sortierung läuft als GLOBALE Store-Sortierung,
    /// die geladenen Seiten kommen bereits sortiert, lokale Nachsortierung
    /// entfällt (Sortierung bleibt über Pagination stabil).
    func resortInPlace() {
        Task { await applyTableSort() }
    }

    /// WP21: Awaitable Sortier-Pfad (View nutzt resortInPlace als Task).
    func applyTableSort() async {
        guard let first = tableSortOrder.first else { return }
        let newSort: TransactionSortOrder
        switch first.keyPath {
        case \.displayDate:
            newSort = first.order == .forward ? .dateAscending : .dateDescending
        case \.effectiveMerchantName:
            newSort = first.order == .forward ? .merchantAscending : .merchantDescending
        case \.amountSortValue:
            newSort = first.order == .forward ? .amountAscending : .amountDescending
        default:
            newSort = .dateDescending
        }
        guard newSort != selectedSort else { return }
        selectedSort = newSort
        await refresh()
    }

    /// WP21: Mobile-Picker-Sortierung in die Table-SortOrder spiegeln.
    func syncTableFromSort() {
        switch selectedSort {
        case .dateAscending: tableSortOrder = [KeyPathComparator(\.displayDate, order: .forward)]
        case .dateDescending: tableSortOrder = [KeyPathComparator(\.displayDate, order: .reverse)]
        case .amountAscending: tableSortOrder = [KeyPathComparator(\.amountSortValue, order: .forward)]
        case .amountDescending: tableSortOrder = [KeyPathComparator(\.amountSortValue, order: .reverse)]
        case .merchantAscending: tableSortOrder = [KeyPathComparator(\.effectiveMerchantName, order: .forward)]
        case .merchantDescending: tableSortOrder = [KeyPathComparator(\.effectiveMerchantName, order: .reverse)]
        }
    }

    private var isUnfiltered: Bool {
        searchText.trimmingCharacters(in: .whitespaces).isEmpty
            && activeFilters.isEmpty && monthFilter == nil && inheritedAnalyticsScope == nil
    }

    private func fetchPage(offset: Int) async throws -> TransactionPage {
        let foldedNeedle = searchText
            .trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()

        return try await dependencies.transactionRepository.transactionPage(
            matching: queryForFetch(foldedNeedle: foldedNeedle),
            sort: selectedSort,
            offset: offset,
            limit: pageSize
        )
    }

    private func queryForFetch(foldedNeedle: String) -> TransactionQuery {
        var query = inheritedAnalyticsScope?.query ?? TransactionQuery()
        if let monthFilter {
            query.dateInterval = monthFilter
        }
        if !foldedNeedle.isEmpty {
            query.searchText = foldedNeedle
        }
        if let filterCategoryID {
            // WP12: Parent als FILTER ist erlaubt, expandiert auf alle
            // Descendants (inkl. der Kategorie selbst).
            query.categoryIDs = CategoryHierarchy().descendantIDs(of: filterCategoryID, in: categories)
        }
        // WP19/WP9: Tag-Filter (ANY und ALL) laufen als DB-Pushdown über die
        // Join-Rows, „Alle Tags" ist global korrekt, kein Best-Effort.
        query.tagIDs = filterTagIDs
        query.tagMatchMode = tagFilterMode == .any ? .any : .all
        if let filterAccountID {
            query.accountIDs = [filterAccountID]
        }
        if let filterStatus {
            query.statuses = [filterStatus]
        }
        // Der frei gewählte Zeitraum hat Vorrang vor einem Monats-Drilldown.
        if let period = filterPeriodInterval {
            query.dateInterval = period
        }
        return query
    }

    private func resolveAnnotations(for transactions: [Transaction]) async throws -> [Transaction] {
        let annotations = try await dependencies.transactionAnnotationRepository.annotations(
            transactionIDs: Set(transactions.map(\.id))
        )
        for annotation in annotations {
            manualKindOverrides[annotation.transactionID] = annotation.manualKindOverride
        }
        return effectiveTransactionResolver.applying(annotations: annotations, to: transactions)
    }

    /// Manuelle Typ-Overrides pro Transaktion (für Detail-UI „Zurücksetzen“).
    private(set) var manualKindOverrides: [Transaction.ID: TransactionKind] = [:]

    /// Undo/Redo (Roadmap #26, AGENTS #31): Die Schritte liegen im
    /// gemeinsamen `UndoService` der App, nicht in diesem Model. So bleiben
    /// sie erhalten, wenn die Liste ausgehängt oder ein Detail-Sheet
    /// geschlossen wird, und ⌘Z erreicht sie aus jedem Bereich.
    var undoService: UndoService { dependencies.undoService }

    var canUndo: Bool { undoService.canUndo }
    var canRedo: Bool { undoService.canRedo }

    /// Namen für Menü-/A11y-Labels („Kategorie rückgängig machen“).
    /// Keine Business-Logik, nur Stack-Spitze.
    var undoActionName: String? { undoService.undoActionName }
    var redoActionName: String? { undoService.redoActionName }

    func undo() async {
        merchantCategoryOffer = nil
        await undoService.undo()
    }

    func redo() async {
        await undoService.redo()
    }

    /// Legt einen Schritt im gemeinsamen Verlauf ab. Der Schritt hält dieses
    /// Model fest, damit die `[weak self]`-Closures auch nach dem Schließen
    /// der View noch schreiben.
    func pushUndo(
        name: String,
        revert: @escaping @MainActor () async -> Void,
        apply: @escaping @MainActor () async -> Void
    ) {
        undoService.register(name: name, owner: self, revert: revert, apply: apply)
    }

    /// Detail-Sheet: lädt die eine Buchung neu, wenn sich die Daten von
    /// außen geändert haben (z. B. ⌘Z eines Schritts aus der Liste oder ein
    /// Bankabruf). Eigene Änderungen sind schon im Speicher aktuell.
    func reloadDetailIfNeeded(transactionID: Transaction.ID) async {
        guard !hasLoadedData
            || singleTransactionID != transactionID
            || dataRevision != lastLocalRevision else { return }
        await load(transactionID: transactionID)
    }

    /// Schreibt eine GESPEICHERTE Buchungszeile und zieht die Liste nach.
    ///
    /// Die Liste hält annotation-aufgelöste Buchungen (Notiz, Tags,
    /// manueller Typ …). So ein Listenobjekt darf nie zurückgeschrieben
    /// werden, sonst wandern Nutzer-Metadaten in die Provider-Fakten und
    /// „Typ zurücksetzen" findet den ursprünglichen Typ nicht mehr.
    func persistAndResync(
        stored transaction: Transaction,
        failureMessage: String = String(localized: "Änderung konnte nicht gespeichert werden.")
    ) async {
        do {
            try await dependencies.transactionRepository.upsert([transaction])
            if let index = transactions.firstIndex(where: { $0.id == transaction.id }) {
                let resolved = try await resolveAnnotations(for: [transaction])
                transactions[index] = resolved.first ?? transaction
            }
            markLocallyChanged()
        } catch {
            actionError = failureMessage
        }
    }

    /// Gespeicherte Zeilen zu Listenobjekten (siehe `persistAndResync`).
    func storedTransactions(for ids: Set<UUID>) async throws -> [UUID: Transaction] {
        Dictionary(
            try await dependencies.transactionRepository.transactions(ids: ids).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Stellt die Annotation wieder her (oder löscht sie). Die Buchungszeile
    /// selbst ändert eine Annotation nie; die Liste wird aus der
    /// gespeicherten Zeile neu aufgelöst.
    func restore(annotation: TransactionAnnotation?, transaction: Transaction) async {
        do {
            if let annotation {
                try await dependencies.transactionAnnotationRepository.upsert([annotation])
                manualKindOverrides[transaction.id] = annotation.manualKindOverride
            } else {
                try await dependencies.transactionAnnotationRepository.delete(transactionID: transaction.id)
                manualKindOverrides[transaction.id] = nil
            }
            if let index = transactions.firstIndex(where: { $0.id == transaction.id }) {
                let stored = try await dependencies.transactionRepository.transaction(id: transaction.id) ?? transaction
                let resolved = try await resolveAnnotations(for: [stored])
                transactions[index] = resolved.first ?? stored
            }
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Rückgängig konnte nicht angewendet werden.")
        }
    }

    func existingAnnotation(for transaction: Transaction) async throws -> TransactionAnnotation? {
        try await dependencies.transactionAnnotationRepository.annotation(transactionID: transaction.id)
    }

    func annotation(for transaction: Transaction) async throws -> TransactionAnnotation {
        if let existing = try await existingAnnotation(for: transaction) {
            return existing
        }
        return TransactionAnnotation.legacyFallback(for: transaction)
    }

    // MARK: - Lookups

    func transaction(withID id: Transaction.ID) -> Transaction? {
        transactions.first { $0.id == id }
    }

    func category(for transaction: Transaction) -> Category? {
        guard let categoryID = transaction.categoryID else { return nil }
        return categoriesByID[categoryID]
    }

    func account(for transaction: Transaction) -> Account? {
        accountsByID[transaction.accountID]
    }

    var parentCategories: [Category] {
        categories.filter { $0.parentID == nil }
    }

    /// WP12: Nur Leaves sind zuweisbar (Parents = aggregation-only).
    /// Parents ohne Kinder gelten als wählbares Leaf.
    var assignableCategories: [Category] {
        CategoryHierarchy().assignableCategories(in: categories)
    }

    var dataRevision: Int { dependencies.changeTracker.revision }

    // MARK: - Single Transaction Actions

    func changeCategory(
        _ transaction: Transaction,
        to categoryID: UUID?,
        offersMerchantChange: Bool = true
    ) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        merchantCategoryOffer = nil
        var updated = transaction
        updated.categoryID = categoryID
        updated.updatedAt = Date()
        transactions[index] = updated
        // Gespeichert wird die Rohzeile mit neuer Kategorie, nicht das
        // annotation-aufgelöste Listenobjekt (siehe `persistAndResync`).
        let previousStored: Transaction
        var stored: Transaction
        do {
            guard let raw = try await dependencies.transactionRepository.transaction(id: transaction.id) else {
                // Die Buchung existiert nicht mehr (z. B. anderswo gelöscht).
                actionError = String(localized: "Die Kategorie konnte nicht gespeichert werden.")
                await refresh()
                return
            }
            previousStored = raw
            stored = raw
            stored.categoryID = categoryID
            stored.updatedAt = updated.updatedAt
            try await dependencies.transactionRepository.upsert([stored])
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Die Kategorie konnte nicht gespeichert werden.")
            await refresh()
            return
        }
        let newStored = stored
        pushUndo(
            name: String(localized: "Kategorie"),
            revert: { [weak self] in
                guard let self else { return }
                await self.persistAndResync(
                    stored: previousStored,
                    failureMessage: String(localized: "Rückgängig konnte nicht angewendet werden.")
                )
            },
            apply: { [weak self] in
                guard let self else { return }
                await self.persistAndResync(stored: newStored)
            }
        )
        if offersMerchantChange {
            await prepareMerchantCategoryOffer(for: updated)
        }
    }

    // MARK: - Annotation Actions

    func toggleReviewed(_ transaction: Transaction, reviewed: Bool) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        do {
            let previousAnnotation = try await existingAnnotation(for: transaction)
            var annotation = try await annotation(for: transaction)
            annotation.reviewed = reviewed
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            pushUndo(
                name: String(localized: "Prüfstatus"),
                revert: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: previousAnnotation, transaction: transaction)
                },
                apply: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: annotation, transaction: transaction)
                }
            )
            transactions[index] = effectiveTransactionResolver.applying(annotation: annotation, to: transaction)
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Der Prüfstatus konnte nicht gespeichert werden.")
            await refresh()
        }
    }

    func toggleExcluded(_ transaction: Transaction, excluded: Bool) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        do {
            let previousAnnotation = try await existingAnnotation(for: transaction)
            var annotation = try await annotation(for: transaction)
            annotation.excludedFromAnalytics = excluded
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            pushUndo(
                name: String(localized: "Analyse-Ausschluss"),
                revert: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: previousAnnotation, transaction: transaction)
                },
                apply: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: annotation, transaction: transaction)
                }
            )
            transactions[index] = effectiveTransactionResolver.applying(annotation: annotation, to: transaction)
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Der Analyse-Ausschluss konnte nicht gespeichert werden.")
            await refresh()
        }
    }

    func updateNote(_ transaction: Transaction, note: String?) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        do {
            let previousAnnotation = try await existingAnnotation(for: transaction)
            var annotation = try await annotation(for: transaction)
            annotation.note = note?.isEmpty == true ? nil : note
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            pushUndo(
                name: String(localized: "Notiz"),
                revert: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: previousAnnotation, transaction: transaction)
                },
                apply: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: annotation, transaction: transaction)
                }
            )
            transactions[index] = effectiveTransactionResolver.applying(annotation: annotation, to: transaction)
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Die Notiz konnte nicht gespeichert werden.")
            await refresh()
        }
    }

    /// Manual Kind Override (Roadmap #64): User-Entscheidung gewinnt über
    /// den Detector; nil entfernt den Override und stellt den ursprünglichen
    /// Typ aus der RAW-Transaktion wieder her (die Annotation speichert ihn
    /// bewusst nicht, der Provider-Fakt bleibt Quelle der Wahrheit).
    /// Aktive Bargeldkonten für „Bargeldabhebung gutschreiben".
    var cashAccounts: [Account] {
        accountsByID.values
            .filter { $0.type == .cash && $0.isActive }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Bankbuchung als Abhebung ins Bargeldkonto spiegeln (Transfer-Paar).
    /// Kein Undo-Eintrag: Die Gegenbuchung ist eine eigene manuelle Buchung,
    /// die sich im Bargeldkonto löschen lässt.
    func mirrorCashWithdrawal(_ transaction: Transaction, into cash: Account) async {
        do {
            let useCase = MirrorCashWithdrawal(dependencies: dependencies)
            let sourceName = accountsByID[transaction.accountID]?.name ?? String(localized: "Konto")
            switch try await useCase.mirror(transaction, into: cash, sourceAccountName: sourceName) {
            case .created:
                dependencies.changeTracker.markChanged()
                await refresh()
            case .alreadyMirrored:
                actionError = String(localized: "Diese Abhebung ist bereits im Bargeldkonto gutgeschrieben.")
            case .currencyMismatch:
                actionError = String(localized: "Bargeldkonto und Transaktion haben unterschiedliche Währungen.")
            case .notEligible:
                actionError = String(localized: "Nur Ausgaben von einem anderen Konto lassen sich als Abhebung gutschreiben.")
            }
        } catch {
            actionError = String(localized: "Die Abhebung konnte nicht gutgeschrieben werden.")
        }
    }

    func setManualKind(_ kind: TransactionKind?, on transaction: Transaction) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        do {
            let previousAnnotation = try await existingAnnotation(for: transaction)
            let rawTransaction = try await dependencies.transactionRepository.transaction(id: transaction.id) ?? transaction
            var annotation = try await annotation(for: transaction)
            annotation.manualKindOverride = kind
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            pushUndo(
                name: String(localized: "Typ"),
                revert: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: previousAnnotation, transaction: transaction)
                },
                apply: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: annotation, transaction: transaction)
                }
            )
            manualKindOverrides[transaction.id] = kind
            let base = kind == nil ? rawTransaction : transaction
            transactions[index] = effectiveTransactionResolver.applying(annotation: annotation, to: base)
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Der Typ konnte nicht gespeichert werden.")
            await refresh()
        }
    }

    /// Setzt die Tag-Zuordnung einer Transaktion vollständig (Roadmap #15).
    func setTags(_ tagIDs: [UUID], on transaction: Transaction) async {
        guard let index = transactions.firstIndex(where: { $0.id == transaction.id }) else { return }
        do {
            let previousAnnotation = try await existingAnnotation(for: transaction)
            var annotation = try await annotation(for: transaction)
            annotation.tagIDs = tagIDs
            annotation.updatedAt = Date()
            try await dependencies.transactionAnnotationRepository.upsert([annotation])
            pushUndo(
                name: String(localized: "Tags"),
                revert: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: previousAnnotation, transaction: transaction)
                },
                apply: { [weak self] in
                    guard let self else { return }
                    await self.restore(annotation: annotation, transaction: transaction)
                }
            )
            transactions[index] = effectiveTransactionResolver.applying(annotation: annotation, to: transaction)
            markLocallyChanged()
        } catch {
            actionError = String(localized: "Die Tags konnten nicht gespeichert werden.")
            await refresh()
        }
    }

    func toggleTag(_ tagID: UUID, on transaction: Transaction) async {
        var tagIDs = transaction.tagIDs ?? []
        if let existingIndex = tagIDs.firstIndex(of: tagID) {
            tagIDs.remove(at: existingIndex)
        } else {
            tagIDs.append(tagID)
        }
        await setTags(tagIDs, on: transaction)
    }

}
