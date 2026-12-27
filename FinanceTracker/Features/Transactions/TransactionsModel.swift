import Foundation

@MainActor
@Observable
final class TransactionsModel {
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
                reloadAfterFilterChange()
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
        clearListFiltersWithoutReload()
        filterReloadTask = filterChanged()
    }
    var tagFilterMode: TagMatchMode = .any {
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
        ranked(transactions.compactMap(\.merchantName), limit: limit)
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

    /// Was eine geladene Liste bestimmt. Ändert es sich, beginnt sie vorn.
    private struct PageRequest: Equatable {
        let query: TransactionQuery
        let sort: TransactionSortOrder
    }

    /// Der geladene Anfang des Suchergebnisses. `count` sind Zeilen der
    /// Abfrage, nicht der Anzeige: Dort steht eine bearbeitete Buchung auch
    /// noch, wenn sie nicht mehr zum Filter passt.
    private struct LoadedRange {
        let request: PageRequest
        let count: Int
        /// Datenstand der Abfrage. Danach können sich Zeilen verschoben
        /// haben, dann gilt `count` nicht mehr als Startpunkt.
        let revision: Int
    }

    private var loadedRange: LoadedRange?

    /// Revision, deren Stand die Liste zeigt (`nil` = noch nicht geladen oder
    /// gerade beim Laden). Eigene Edits (Kategorie, Prüfstatus, Tags,
    /// Undo …) sind im Speicher nachgezogen und rücken sie mit vor; nur eine
    /// Differenz zu `dataRevision` lädt neu (vorher: DB-Roundtrip +
    /// Tabellen-Reset pro Checkbox-Klick).
    private(set) var loadedRevision: Int?

    func markLocallyChanged() {
        dependencies.changeTracker.markChanged(shownBy: &loadedRevision)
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
        setCategories(fetched)
    }

    private func setCategories(_ fetched: [Category]) {
        categories = fetched.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        categoriesByID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) }
        )
    }

    private func applyMetadata(categories: [Category], accounts: [Account], tags: [Tag]) {
        setCategories(categories)
        accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        allTags = tags.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
        searchText = ""
        monthFilter = nil
        inheritedAnalyticsScope = nil
        clearListFiltersWithoutReload()
    }

    private func clearListFiltersWithoutReload() {
        suppressesFilterReload = true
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

    /// Lädt nur neu, wenn sich etwas geändert hat, das die Liste noch nicht
    /// zeigt (Import, andere Ansichten). Eigene Änderungen stehen schon da.
    /// Mehrere Änderungen kurz hintereinander laden einmal.
    func refreshIfStale() async {
        guard dataRevision != loadedRevision else { return }
        if loadState != .idle {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }
        await refresh()
    }

    /// Lädt die Liste neu, bei gleicher Suche so weit, wie sie schon geladen
    /// war: Wer weit unten liest, bleibt dort.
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
        // Eine eigene Änderung während des Ladens steht evtl. nicht im
        // Ergebnis; ohne aktuellen Stand lädt die Liste danach noch einmal.
        let revision = dataRevision
        loadedRevision = nil
        // Ein laufendes Nachladen ist damit überholt; sein Ende würde das
        // Flag wegen der Generation nicht mehr zurücksetzen.
        isLoadingPage = false
        var failure: String?
        defer {
            if generation == loadGeneration {
                loadState = failure.map { .failed($0) } ?? .loaded
                if failure == nil { loadedRevision = revision }
            }
        }

        do {
            let request = pageRequest
            let limit = loadedRange.map { $0.request == request ? max(pageSize, $0.count) : pageSize } ?? pageSize
            async let pageTask = fetchPage(request, offset: 0, limit: limit)
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let accountsTask = dependencies.accountRepository.accounts()
            async let tagsTask = dependencies.tagRepository.tags()

            let page = try await pageTask
            let resolved = try await resolveAnnotations(for: page.transactions)
            guard generation == loadGeneration else { return }

            transactions = resolved
            detachedTransactionIDs = []
            canLoadMore = page.hasMore
            loadedRange = LoadedRange(request: request, count: page.transactions.count, revision: revision)
            if !transactions.isEmpty {
                hasNoTransactionsAtAll = false
            } else if isUnfiltered {
                hasNoTransactionsAtAll = true
            }

            applyMetadata(categories: try await categoriesTask, accounts: try await accountsTask, tags: try await tagsTask)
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
        let revision = dataRevision
        loadedRevision = nil
        var failure: String?
        defer {
            loadState = failure.map { .failed($0) } ?? .loaded
            if failure == nil { loadedRevision = revision }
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
            applyMetadata(categories: try await categoriesTask, accounts: try await accountsTask, tags: try await tagsTask)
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
            let request = pageRequest
            var start = 0
            var page: TransactionPage
            var resolved: [Transaction]
            var revision: Int
            repeat {
                revision = dataRevision
                let loaded = loadedRange?.request == request ? loadedRange : nil
                // Hat sich seit dem Laden etwas geändert, liegen die Zeilen
                // nicht mehr an derselben Stelle: den Anfang mitladen.
                let isCurrent = loaded?.revision == revision
                start = isCurrent ? loaded?.count ?? 0 : 0
                page = try await fetchPage(
                    request, offset: start, limit: pageSize + (isCurrent ? 0 : loaded?.count ?? 0)
                )
                resolved = try await resolveAnnotations(for: page.transactions)
                guard generation == loadGeneration else { return }
            } while dataRevision != revision
            canLoadMore = page.hasMore
            loadedRange = LoadedRange(request: request, count: start + page.transactions.count, revision: revision)

            // Angehängte Buchungen bleiben hinter den Seiten, bis ihre
            // eigene Seite kommt; doppelt erscheinen sie nie.
            let pageIDs = Set(resolved.map(\.id))
            let detached = transactions.filter { detachedTransactionIDs.contains($0.id) && !pageIDs.contains($0.id) }
            let earlier = start == 0 ? [] : transactions.filter { !detachedTransactionIDs.contains($0.id) }
            transactions = earlier + resolved + detached
            detachedTransactionIDs = Set(detached.map(\.id))
            await attachPinnedTransactionIfNeeded()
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
        clearListFiltersWithoutReload()
        return filterChanged()
    }

    var monthFilterTitle: String? {
        guard let monthFilter else { return nil }
        return AppDateFormatter.monthYear(monthFilter.start)
    }

    /// WP21: Spaltenkopf-Sortierung läuft als GLOBALE Store-Sortierung,
    /// die geladenen Seiten kommen bereits sortiert, lokale Nachsortierung
    /// entfällt (Sortierung bleibt über Pagination stabil).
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

    private var pageRequest: PageRequest {
        let foldedNeedle = searchText
            .trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
        return PageRequest(query: queryForFetch(foldedNeedle: foldedNeedle), sort: selectedSort)
    }

    private func fetchPage(_ request: PageRequest, offset: Int, limit: Int) async throws -> TransactionPage {
        try await dependencies.transactionRepository.transactionPage(
            matching: request.query, sort: request.sort, offset: offset, limit: limit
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
        query.tagMatchMode = tagFilterMode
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
        return effectiveTransactionResolver.applying(annotations: annotations, to: transactions)
    }

    /// Undo/Redo (Roadmap #26, AGENTS #31): Die Schritte liegen im
    /// gemeinsamen `UndoService` der App, nicht in diesem Model. So bleiben
    /// sie erhalten, wenn die Liste ausgehängt oder ein Detail-Sheet
    /// geschlossen wird, und ⌘Z erreicht sie aus jedem Bereich.
    var undoService: UndoService { dependencies.undoService }

    var canUndo: Bool { undoService.canUndo }
    var canRedo: Bool { undoService.canRedo }

    /// Namen für Menü-/A11y-Labels („Kategorie rückgängig machen“).
    var undoActionName: String? { undoService.undoActionName }
    var redoActionName: String? { undoService.redoActionName }

    func undo() async {
        merchantCategoryOffer = nil
        await undoService.undo()
    }

    func redo() async {
        await undoService.redo()
    }

    /// Detail-Sheet: lädt die eine Buchung neu, wenn sich die Daten von
    /// außen geändert haben (z. B. ⌘Z eines Schritts aus der Liste oder ein
    /// Bankabruf). Eigene Änderungen sind schon im Speicher aktuell.
    func reloadDetailIfNeeded(transactionID: Transaction.ID) async {
        guard singleTransactionID != transactionID || dataRevision != loadedRevision else { return }
        await load(transactionID: transactionID)
    }

    // MARK: - Buchungen ändern

    /// Bricht eine Aktion mit einer eigenen Meldung ab.
    struct EditFailure: Error {
        let message: String
    }

    /// Gemeinsamer Weg aller Änderungen an Kategorie, Annotation und
    /// Händler-Regel: schreiben, EIN Undo-Schritt für alles Geschriebene
    /// (auch wenn ein späterer Teil scheitert), Liste nachziehen.
    @discardableResult
    func recordEdit(
        undoName: String,
        failureMessage: String,
        _ edit: @MainActor (inout TransactionEditChange) async throws -> Void
    ) async -> Bool {
        var change = TransactionEditChange()
        var failure: String?
        do {
            try await edit(&change)
        } catch {
            failure = (error as? EditFailure)?.message ?? failureMessage
        }
        let writtenIDs = change.transactionIDs
        let hasWritten = !change.isEmpty
        undoService.register(change, name: undoName, owner: self, using: dependencies) { [weak self] failure in
            if let failure {
                self?.actionError = failure
            } else {
                await self?.showWritten(writtenIDs)
            }
        }
        if let failure {
            if hasWritten { dependencies.changeTracker.markChanged() }
            await refresh()
            actionError = failure
            return false
        }
        if hasWritten { await showWritten(writtenIDs) }
        return true
    }

    /// Ändert Buchungen der Liste. Geschrieben wird immer die gespeicherte
    /// Buchung, nie das annotation-aufgelöste Listenobjekt: Sonst wandern
    /// Nutzer-Metadaten in die Provider-Fakten und „Typ zurücksetzen“ findet
    /// den ursprünglichen Typ nicht mehr.
    func edit(
        _ ids: Set<Transaction.ID>,
        undoName: String,
        failureMessage: String,
        category: (@Sendable (Transaction) -> Category.ID?)? = nil,
        annotation: (@Sendable (inout TransactionAnnotation) -> Void)? = nil
    ) async {
        let shownIDs = ids.intersection(transactions.map(\.id))
        guard !shownIDs.isEmpty else { return }
        await recordEdit(
            undoName: shownIDs.count > 1 ? "\(undoName) (\(shownIDs.count))" : undoName,
            failureMessage: failureMessage
        ) { change in
            let stored = try await change.write(
                shownIDs, category: category, annotation: annotation, using: dependencies
            )
            // Keine davon existiert noch (z. B. anderswo gelöscht).
            guard !stored.isEmpty else { throw EditFailure(message: failureMessage) }
        }
    }

    /// Zieht geschriebene Buchungen in der Liste nach und meldet die Änderung.
    private func showWritten(_ ids: Set<Transaction.ID>) async {
        do {
            let shownIDs = ids.intersection(transactions.map(\.id))
            if !shownIDs.isEmpty {
                let stored = try await dependencies.transactionRepository.transactions(ids: shownIDs)
                replaceRows(with: try await resolveAnnotations(for: stored))
            }
            markLocallyChanged()
        } catch {
            dependencies.changeTracker.markChanged()
            await refresh()
        }
    }

    /// Einzige Stelle, die geladene Zeilen austauscht. Sie sucht jede Zeile
    /// beim Schreiben über die ID: Während des Speicherns kann die Liste neu
    /// geladen worden sein.
    private func replaceRows(with rows: [Transaction]) {
        let rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        transactions = transactions.map { rowsByID[$0.id] ?? $0 }
    }

    // MARK: - Lookups

    func transaction(withID id: Transaction.ID) -> Transaction? {
        transactions.first { $0.id == id }
    }

    func category(for transaction: Transaction) -> Category? {
        guard let categoryID = transaction.categoryID else { return nil }
        return categoriesByID[categoryID]
    }

    var parentCategories: [Category] {
        categories.filter { $0.parentID == nil }
    }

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
        await setCategory(
            of: transaction.id, to: categoryID, remembersMerchant: false, offersMerchantChange: offersMerchantChange
        )
    }

    /// Mit `rememberMerchant` gilt die Auswahl auch künftig für denselben
    /// Händler und sofort für dessen noch offene Buchungen. Ein Schritt im
    /// Verlauf: ⌘Z nimmt Buchung, Regel und mitgezogene Buchungen zurück.
    func assignCategory(
        _ transaction: Transaction,
        to categoryID: UUID?,
        rememberMerchant: Bool
    ) async {
        await setCategory(
            of: transaction.id, to: categoryID, remembersMerchant: rememberMerchant, offersMerchantChange: true
        )
    }

    private func setCategory(
        of id: Transaction.ID,
        to categoryID: Category.ID?,
        remembersMerchant: Bool,
        offersMerchantChange: Bool
    ) async {
        guard transaction(withID: id) != nil else { return }
        merchantCategoryOffer = nil
        let failureMessage = String(localized: "Die Kategorie konnte nicht gespeichert werden.")
        let isSaved = await recordEdit(
            undoName: String(localized: "Kategorie"),
            failureMessage: failureMessage
        ) { change in
            guard let stored = try await change.write(
                [id], category: { _ in categoryID }, using: dependencies
            ).first else {
                throw EditFailure(message: failureMessage)
            }
            guard remembersMerchant, let categoryID else { return }
            do {
                _ = try await change.learnMerchant(of: stored, categoryID: categoryID, using: dependencies)
            } catch {
                throw EditFailure(message: String(
                    localized: "Die Kategorie wurde gesetzt, konnte für diesen Händler aber nicht gemerkt werden."
                ))
            }
        }
        // Erst nach dem Lernen: Dann zählt die Rückfrage nur noch die
        // Buchungen, die eine andere Kategorie haben.
        if isSaved, offersMerchantChange, let updated = transaction(withID: id) {
            await prepareMerchantCategoryOffer(for: updated)
        }
    }

    // MARK: - Annotation Actions

    func toggleReviewed(_ transaction: Transaction, reviewed: Bool) async {
        await edit(
            [transaction.id],
            undoName: String(localized: "Prüfstatus"),
            failureMessage: String(localized: "Der Prüfstatus konnte nicht gespeichert werden."),
            annotation: { $0.reviewed = reviewed }
        )
    }

    func toggleExcluded(_ transaction: Transaction, excluded: Bool) async {
        await edit(
            [transaction.id],
            undoName: String(localized: "Analyse-Ausschluss"),
            failureMessage: String(localized: "Der Analyse-Ausschluss konnte nicht gespeichert werden."),
            annotation: { $0.excludedFromAnalytics = excluded }
        )
    }

    func updateNote(_ transaction: Transaction, note: String?) async {
        await edit(
            [transaction.id],
            undoName: String(localized: "Notiz"),
            failureMessage: String(localized: "Die Notiz konnte nicht gespeichert werden."),
            annotation: { $0.note = note?.isEmpty == true ? nil : note }
        )
    }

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

    /// Manual Kind Override (Roadmap #64): User-Entscheidung gewinnt über
    /// den Detector; nil entfernt den Override und stellt den ursprünglichen
    /// Typ aus der RAW-Transaktion wieder her (die Annotation speichert ihn
    /// bewusst nicht, der Provider-Fakt bleibt Quelle der Wahrheit).
    func setManualKind(_ kind: TransactionKind?, on transaction: Transaction) async {
        await edit(
            [transaction.id],
            undoName: String(localized: "Typ"),
            failureMessage: String(localized: "Der Typ konnte nicht gespeichert werden."),
            annotation: { $0.manualKindOverride = kind }
        )
    }

    func toggleTag(_ tagID: UUID, on transaction: Transaction) async {
        // Was der Nutzer sieht, entscheidet über Hinzufügen oder Entfernen;
        // geändert wird die gespeicherte Liste.
        let isRemoving = (transaction.tagIDs ?? []).contains(tagID)
        await edit(
            [transaction.id],
            undoName: String(localized: "Tags"),
            failureMessage: String(localized: "Die Tags konnten nicht gespeichert werden."),
            annotation: { isRemoving ? $0.removeTag(tagID) : $0.addTag(tagID) }
        )
    }
}

extension TransactionAnnotation {
    mutating func addTag(_ tagID: Tag.ID) {
        guard tagIDs?.contains(tagID) != true else { return }
        tagIDs = (tagIDs ?? []) + [tagID]
    }

    mutating func removeTag(_ tagID: Tag.ID) {
        tagIDs?.removeAll { $0 == tagID }
    }
}
