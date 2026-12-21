import SwiftUI

struct TransactionsView: View {
    /// iOS: dieselbe Liste als Bereich zum Stöbern oder als Such-Tab.
    enum Presentation {
        case browse
        case search
    }

    let dependencies: AppDependencies
    /// WP24: Ausstehende Palette-Route (Transaktion/Tag).
    var pendingRoute: Binding<PaletteRoute?>
    var reviewCount: Int?
    var presentation: Presentation

    init(
        dependencies: AppDependencies,
        pendingRoute: Binding<PaletteRoute?>,
        reviewCount: Int? = nil,
        presentation: Presentation = .browse
    ) {
        self.dependencies = dependencies
        self.pendingRoute = pendingRoute
        self.reviewCount = reviewCount
        self.presentation = presentation
    }

    var body: some View {
        #if os(macOS)
        MacTransactionsContent(dependencies: dependencies, pendingRoute: pendingRoute, reviewCount: reviewCount)
        #else
        MobileTransactionsContent(dependencies: dependencies, pendingRoute: pendingRoute, reviewCount: reviewCount, presentation: presentation)
        #endif
    }

    /// Routen, die die Transaktionsansicht selbst konsumiert. Alle anderen
    /// (Kategorie, Konto, Abschnitt …) gehören anderen, evtl. gleichzeitig
    /// gemounteten Bereichen und dürfen hier nicht gelöscht werden.
    static func ownsRoute(_ route: PaletteRoute) -> Bool {
        switch route {
        case .transaction, .tag, .transactionsMonth, .transactionsScope, .reviewQueue:
            true
        case .section, .settings, .account, .category:
            false
        }
    }

    /// Nimmt eine ausstehende Route nur, wenn diese Ansicht sie besitzt, und
    /// leert dann die Bindung. Eine fremde Route bleibt für ihr Ziel liegen
    /// (`nil` zurück). Beide Plattform-Varianten nutzen genau diese Entscheidung.
    static func takeOwnedRoute(from pendingRoute: Binding<PaletteRoute?>) -> PaletteRoute? {
        guard let route = pendingRoute.wrappedValue, ownsRoute(route) else { return nil }
        pendingRoute.wrappedValue = nil
        return route
    }
}

#if os(macOS)

private struct MacTransactionsContent: View {
    private let dependencies: AppDependencies
    @Environment(\.isWorkspaceActive) private var isWorkspaceActive
    @State private var model: TransactionsModel
    @State private var selection: Set<Transaction.ID> = []
    @State private var inspector = TransactionInspectorState()
    @State private var activeSheet: TransactionSheet?
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isTableFocused: Bool
    let reviewCount: Int?

    private enum TransactionSheet: String, Identifiable {
        case addTransaction
        case addDataSource
        case reviewQueue
        var id: String { rawValue }
    }

    /// WP24: Ausstehende Palette-Route (Transaktion/Tag), konsumiert beim
    /// ersten Aufbau der Ansicht.
    var pendingRoute: Binding<PaletteRoute?>

    init(dependencies: AppDependencies, pendingRoute: Binding<PaletteRoute?>, reviewCount: Int?) {
        self.dependencies = dependencies
        _model = State(initialValue: TransactionsModel(dependencies: dependencies))
        self.pendingRoute = pendingRoute
        self.reviewCount = reviewCount
    }

    var body: some View {
        @Bindable var model = model

        // Detailbereich als fester HStack wie bei Budgets/Wiederkehrend: Der
        // native `.inspector`-Split-Container nahm die ideale Höhe seines
        // Inhalts an (weit über Fensterhöhe) und schob Lade-/Leerzustände aus
        // dem sichtbaren Bereich.
        DetailPaneLayout(
            isPresented: isWorkspaceActive && inspector.isPresented,
            paneWidth: 340,
            paneAccessibilityLabel: String(localized: "Transaktionsdetails")
        ) {
            VStack(spacing: 0) {
                header
                // Mit offenem Detailbereich steht die Rückfrage dort, direkt
                // bei der geänderten Kategorie.
                if let offer = model.merchantCategoryOffer, !(isWorkspaceActive && inspector.isPresented) {
                    MerchantCategoryOfferView(
                        offer: offer,
                        onApply: { Task { await model.applyMerchantCategoryOffer() } },
                        onDismiss: { model.dismissMerchantCategoryOffer() }
                    )
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                    .padding(.bottom, AppSpacing.s)
                }
                Group {
                    switch ScreenState(load: model.loadState, hasContent: !model.transactions.isEmpty) {
                    case .failed(let errorMessage):
                        ErrorStateView(message: errorMessage) {
                            Task { await model.refresh() }
                        }
                    case .loading:
                        LoadingStateView()
                    case .empty:
                        transactionEmptyState
                    case .content:
                        // MacUX-Audit: Tabelle in eigenem View-Kontext, Inspector-
                        // Toggle, Toolbar- und Suche-Zustände re-evaluieren nicht
                        // mehr die Table-Observation-Kette (Inspector-Lag).
                        // P0 (#31): Doppelklick öffnet den Inspector explizit,
                        // eine Auswahl allein öffnet ihn nicht mehr.
                        MacTransactionsTable(model: model, selection: $selection)
                            .tableCard()
                            .focused($isTableFocused)
                            .accessibilityIdentifier("screen-ready-transactions")
                            .contextMenu(forSelectionType: Transaction.ID.self) { _ in
                                EmptyView()
                            } primaryAction: { ids in
                                guard !ids.isEmpty else { return }
                                selection = ids
                                isSearchFocused = false
                                inspector.openExplicitly()
                            }
                            // Entf/⌫: manuell erfasste Buchung löschen (mit
                            // Rückfrage und Rückgängig). Bankbuchungen nicht.
                            .onDeleteCommand { model.requestDeletion(ofSelection: selection) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } pane: {
            TransactionInspectorPane(model: model, dependencies: dependencies, selection: selection, isPresented: inspector.isPresented)
        }
        .background(AppPalette.canvas)
        .workspaceToolbar { macToolbar }
        .modifier(TransactionFocusedActions(
            isSearchFocused: $isSearchFocused,
            quickActions: transactionQuickActions,
            undoActions: transactionUndoActions,
            model: model
        ))
        .manualTransactionPresenter(model, dependencies: dependencies)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addTransaction:
                AddTransactionSheet(dependencies: dependencies) {
                    Task { await model.refresh() }
                }
            case .addDataSource:
                AddDataSourceView(dependencies: dependencies) {
                    activeSheet = nil
                }
                .frame(width: 520, height: 620)
            case .reviewQueue:
                ReviewQueueView(dependencies: dependencies, showsDismissButton: true)
                    .frame(width: 720, height: 540)
            }
        }
        .onChange(of: isWorkspaceActive) { _, active in
            if !active {
                isSearchFocused = false
                isTableFocused = false
            }
        }
        .onChange(of: selection) { _, newSelection in
            // Ein Deep-Link-Ziel bleibt nur gebunden, solange es ausgewählt ist.
            if let pinned = model.pinnedTransactionID, !newSelection.contains(pinned) {
                model.unpin(transactionID: pinned)
            }
            isSearchFocused = false
            isTableFocused = true
            // P0 (#31): Eine (neue) Auswahl öffnet den Inspector NICHT
            // automatisch, er öffnet erst bei Doppelklick, Info-Button
            // oder ⌘I. Das Leeren der Auswahl schließt ihn nicht
            // zwangsläufig (State-Regel: TransactionInspectorState).
            inspector.selectionDidChange()
        }
        .onChange(of: model.searchText) { _, _ in
            model.searchTextChanged()
        }
        .workspaceNavigationTitle(String(localized: "Transaktionen"))
        .task(id: model.dataRevision) {
            // MacUX-Perf: Nur EXTERNE Änderungen (Import, andere Screens)
            // lösen einen Re-Fetch aus, eigene Edits sind in-memory
            // aktuell (Revisionen entsprechen sich) und würden sonst pro
            // Klick die erste DB-Seite neu laden und die Tabelle zurück-
            // setzen. Externe Stürme coalescen in 250 ms; Deep-Links
            // werden weiterhin konsumiert.
            if !model.hasLoadedData || model.dataRevision != model.lastLocalRevision {
                if model.hasLoadedData {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                }
                await model.refresh()
            }
            consumePendingRoute()
        }
        .onChange(of: model.tableSortOrder) { _, _ in
            // WP21: Spaltenkopf-Klick → globale Store-Sortierung.
            model.resortInPlace()
        }
        .onChange(of: model.filterCategoryID) { _, _ in
            model.filterChanged()
        }
        .onChange(of: pendingRoute.wrappedValue) { _, route in
            // WP24/MacUX-Perf: Deep-Link, während der Screen bereits
            // sichtbar ist (kein Revisions-Bump → kein `.task`-Re-Fire).
            guard route != nil else { return }
            consumePendingRoute()
        }
    }

    private var transactionSearchField: some View {
        @Bindable var model = model
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Händler oder Beschreibung", text: $model.searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .accessibilityIdentifier("transactions-search")
                // macOS-Konvention: Esc leert das Suchfeld bzw. verlässt es.
                .onExitCommand {
                    if model.searchText.isEmpty {
                        isSearchFocused = false
                    } else {
                        model.searchText = ""
                    }
                }
            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Suche leeren")
                .help("Suche leeren")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(AppPalette.sunken, in: RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous))
        .frame(width: 280)
    }

    /// Kopfbereich als normaler Stack statt `safeAreaInset`: In Kombination mit
    /// `.inspector` wuchs der Split-Container sonst über die Fensterhöhe hinaus
    /// und schob Lade-/Leerzustand aus dem sichtbaren Bereich.
    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(
                String(localized: "Transaktionen"),
                eyebrow: String(localized: "Alltag")
            ) {
                Button { activeSheet = .reviewQueue } label: {
                    HStack(spacing: 6) {
                        if (reviewCount ?? 0) > 0 {
                            Circle().fill(AppPalette.warning).frame(width: 6, height: 6)
                        }
                        Text(reviewButtonTitle)
                    }
                }
                .secondaryActionStyle()
                .accessibilityLabel(reviewAccessibilityLabel)
                .accessibilityIdentifier("transaction-review-queue-button")
            }
            HStack(spacing: 12) {
                transactionSearchField
                filterMenu
                Spacer(minLength: 0)
                if !visibleSelection.isEmpty { bulkActionBar }
            }
            if model.filterPeriod == .custom {
                customPeriodBar
            }
        }
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        .padding(.top, AppSpacing.xl)
        .padding(.bottom, AppSpacing.l)
        .workspaceCanvas()
        if let scope = model.inheritedAnalyticsScope {
            HStack {
                Text(scope.summary).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Analysefilter entfernen") { model.setMonthFilter(nil) }
                    .accessibilityIdentifier("transactions-clear-analytics-scope")
            }
            .padding(AppSpacing.m)
        }
        if model.inheritedAnalyticsScope == nil, let monthTitle = model.monthFilterTitle {
            HStack {
                Label(monthTitle, systemImage: "calendar")
                Spacer()
                Button("Monatsfilter entfernen") { model.setMonthFilter(nil) }
            }
            .font(.callout)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
        // Nachladefehler trotz Inhalt: Hinweis mit Neuladen; Aktionsfehler
        // (Speichern, Löschen) als eigener Hinweis ohne Neuladen.
        if !model.transactions.isEmpty, let error = model.loadState.failureMessage {
            HStack {
                Label(error, systemImage: "exclamationmark.triangle")
                Spacer()
                Button("Erneut laden") { Task { await model.refresh() } }
            }
            .font(.callout).padding(AppSpacing.m)
            .background(AppTone.warning.foregroundColor.opacity(0.1), in: RoundedRectangle(cornerRadius: AppRadius.medium))
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
        }
        if let error = model.actionError {
            InlineNotice(message: error, tone: .warning, onDismiss: { model.dismissActionError() })
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.bottom, AppSpacing.s)
        }
    }

    @ViewBuilder
    private var transactionEmptyState: some View {
        if model.activeFilterCount > 0 {
            // Leer wegen Filter ≠ leer wegen fehlender Daten. Auch mit
            // Suchtext bleibt der Weg zurück sichtbar.
            let query = model.searchText.trimmingCharacters(in: .whitespaces)
            EmptyStateView(
                title: String(localized: "Keine Treffer für diese Filter"),
                message: !query.isEmpty
                    ? String(localized: "Mit diesen Filtern gibt es keine Transaktion zu „\(query)“.")
                    : (model.activeFilters == [.status(.pending)]
                        ? String(localized: "Gerade ist keine Transaktion vorgemerkt.")
                        : ""),
                systemImage: "line.3.horizontal.decrease.circle"
            ) {
                Button("Filter zurücksetzen") {
                    model.resetFilters()
                }
                .primaryActionStyle()
            }
        } else if model.searchText.isEmpty {
            EmptyStateView(
                title: String(localized: "Noch keine Transaktionen"),
                message: String(localized: "Verbinde eine Datenquelle oder erfasse die erste Transaktion manuell."),
                systemImage: "list.bullet.rectangle.fill"
            ) {
                ActionRow(spacing: AppSpacing.s) {
                    Button("Daten hinzufügen") {
                        activeSheet = .addDataSource
                    }
                    .primaryActionStyle()

                    Button("Transaktion erfassen") {
                        activeSheet = .addTransaction
                    }
                    .secondaryActionStyle()
                }
            }
        } else if model.monthFilter != nil {
            // Monats- oder Analysefilter: Entfernen steht im Banner darüber.
            EmptyStateView(
                title: String(localized: "Keine Treffer"),
                message: String(localized: "Im gewählten Zeitraum gibt es keine Transaktion zu „\(model.searchText.trimmingCharacters(in: .whitespaces))“."),
                systemImage: "magnifyingglass"
            )
        } else {
            ContentUnavailableView.search(text: model.searchText)
        }
    }

    /// WP24: Deep-Link-Konsum, exaktes Ziel statt Sektionswechsel.
    private func consumePendingRoute() {
        // Fremde Routen bleiben liegen: MacRootView hält mehrere Bereiche
        // gemountet, das Ziel (Analyse, Konten …) konsumiert sie selbst.
        guard let route = TransactionsView.takeOwnedRoute(from: pendingRoute) else { return }
        switch route {
        case .transaction(let id):
            selection = [id]
            // P0: Deep-Link ist ein explizites Öffnungs-Ziel (kein
            // Auto-Open bei normaler Auswahl).
            inspector.openExplicitly()
            // Liegt die Buchung hinter den geladenen Seiten oder verdecken
            // Suche/Filter sie, lädt das Model sie gezielt nach.
            Task { await model.focus(transactionID: id) }
        case .tag(let tagID):
            // Sprung zu einem Tag zeigt alle seine Buchungen: alte Suche,
            // Filter und Monatsauswahl gelten dafür nicht mehr.
            model.searchText = ""
            model.setMonthFilter(nil)
            model.resetFilters()
            model.filterTagIDs = Set([tagID])
            model.tagFilterMode = .any
            Task { await model.refresh() }
        case .transactionsMonth(let interval):
            // MacUX-Audit: Cashflow-Klick → Monat gefiltert anzeigen.
            model.setMonthFilter(interval)
        case .transactionsScope(let scope):
            model.setAnalyticsScope(scope)
        case .reviewQueue:
            activeSheet = .reviewQueue
        default:
            break
        }
    }

    /// WP22: Quick-Actions nur bei aktiver Auswahl und OHNE Texteingabe-
    /// Fokus, der Buchstaben-Shortcut R schreibt sonst in das Suchfeld.
    private var transactionQuickActions: TransactionQuickActions? {
        let selectedTransactions = model.visibleTransactions.filter { selection.contains($0.id) }
        guard !selectedTransactions.isEmpty, !isSearchFocused else { return nil }
        let selectedIDs = Set(selectedTransactions.map(\.id))
        let reviewed = !selectedTransactions.allSatisfy(\.reviewed)
        return TransactionQuickActions(
            toggleReviewed: {
                Task { await model.bulkToggleReviewed(reviewed, for: selectedIDs) }
            },
            selectAll: { selection = Set(model.visibleTransactions.map(\.id)) },
            clearSelection: { selection = [] }
        )
    }

    /// P1 (Roadmap #26, #31): Undo/Redo nur ohne Suche-Fokus, sonst
    /// schreibt ⌘Z in das Suchfeld statt Transaktions-Edits zurückzunehmen.
    /// Die View ruft nur das Model auf (keine Business-Logik hier).
    private var transactionUndoActions: TransactionUndoActions? {
        guard !isSearchFocused else { return nil }
        guard model.canUndo || model.canRedo else {
            return TransactionUndoActions(
                undo: { Task { await model.undo() } },
                redo: { Task { await model.redo() } },
                canUndo: false,
                canRedo: false,
                undoName: nil,
                redoName: nil
            )
        }
        return TransactionUndoActions(
            undo: { Task { await model.undo() } },
            redo: { Task { await model.redo() } },
            canUndo: model.canUndo,
            canRedo: model.canRedo,
            undoName: model.undoActionName,
            redoName: model.redoActionName
        )
    }

    private var macToolbar: some ToolbarContent {
        ToolbarItemGroup {
            if model.canUndo || model.canRedo { undoRedoButtons }
            Button {
                activeSheet = .addTransaction
            } label: {
                Label("Neue Transaktion", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: .command)
            .accessibilityLabel("Neue Transaktion erfassen")
            .accessibilityIdentifier("transaction-add-button")
            .help("Neue Transaktion erfassen (⌘N)")

            Button {
                inspector.toggle()
            } label: {
                Label("Transaktionsdetails", systemImage: "sidebar.trailing")
            }
            .keyboardShortcut("i", modifiers: .command)
            .accessibilityLabel(inspector.isPresented ? String(localized: "Transaktionsdetails ausblenden") : String(localized: "Transaktionsdetails einblenden"))
            .help(inspector.isPresented ? String(localized: "Transaktionsdetails ausblenden (⌘I)") : String(localized: "Transaktionsdetails einblenden (⌘I)"))


        }
    }

    private var reviewButtonTitle: String {
        guard let reviewCount, reviewCount > 0 else { return String(localized: "Prüfliste") }
        return String(localized: "Prüfen · \(reviewCount)")
    }

    private var reviewAccessibilityLabel: String {
        reviewCount.map { String(localized: "Prüfliste öffnen, \($0) offen") } ?? String(localized: "Prüfliste öffnen")
    }

    /// P1: Toolbar Undo/Redo (nur Model aufrufen, Disabled-States +
    /// A11y-Labels). Shortcuts liefert das Edit-Menü (FinanceCommands).
    @ViewBuilder
    private var undoRedoButtons: some View {
        Button {
            Task { await model.undo() }
        } label: {
            Label("Rückgängig", systemImage: "arrow.uturn.backward")
        }
        .disabled(!model.canUndo)
        .accessibilityLabel(model.undoActionName.map { String(localized: "„\($0)“ rückgängig machen") } ?? String(localized: "Rückgängig machen (keine Aktion verfügbar)"))
        .accessibilityIdentifier("transaction-undo-button")

        Button {
            Task { await model.redo() }
        } label: {
            Label("Wiederholen", systemImage: "arrow.uturn.forward")
        }
        .disabled(!model.canRedo)
        .accessibilityLabel(model.redoActionName.map { String(localized: "„\($0)“ wiederholen") } ?? String(localized: "Wiederholen (keine Aktion verfügbar)"))
        .accessibilityIdentifier("transaction-redo-button")
    }

    /// Auswahl, die in der aktuellen Suche/Filterung sichtbar ist. Bulk-
    /// Aktionen dürfen nie auf weggefilterte, unsichtbare Zeilen wirken.
    private var visibleSelection: Set<Transaction.ID> {
        guard !selection.isEmpty else { return [] }
        return selection.intersection(model.visibleTransactions.map(\.id))
    }

    /// Bulk-Action-Bar (Roadmap #24): sichtbar ab 1 Auswahl.
    private var bulkActionBar: some View {
        Menu {
            Menu("Kategorie ändern") {
                Button("Ohne Kategorie") {
                    Task { await model.bulkChangeCategory(nil, for: visibleSelection) }
                }
                Button("Neue Kategorie …") {
                    model.categoryCreationTarget = .selection(visibleSelection)
                }
                Divider()
                ForEach(model.assignableCategories) { cat in
                    Button(cat.name) {
                        Task { await model.bulkChangeCategory(cat.id, for: visibleSelection) }
                    }
                }
            }

            tagBulkMenu

            Button("Als geprüft markieren") {
                Task { await model.bulkToggleReviewed(true, for: visibleSelection) }
            }
            Button("Als ungeprüft markieren") {
                Task { await model.bulkToggleReviewed(false, for: visibleSelection) }
            }

            Divider()
            Button("Aus Analyse ausschließen") {
                Task { await model.bulkExclude(true, for: visibleSelection) }
            }
            Button("In Analyse einschließen") {
                Task { await model.bulkExclude(false, for: visibleSelection) }
            }
        } label: {
            Label("\(visibleSelection.count) ausgewählt", systemImage: "checkmark.circle.fill")
        }
        .accessibilityLabel("\(visibleSelection.count) Transaktionen ausgewählt, Bulk-Aktionen")
    }

    /// Bulk-Tags (Roadmap #17): mehrere Tags hinzufügen/entfernen.
    private var tagBulkMenu: some View {
        Menu("Tags") {
            Menu("Hinzufügen") {
                ForEach(model.allTags) { tag in
                    Button(tag.name) {
                        Task { await model.bulkAddTag(tag.id, for: visibleSelection) }
                    }
                }
            }
            Menu("Entfernen") {
                ForEach(model.allTags) { tag in
                    Button(tag.name) {
                        Task { await model.bulkRemoveTag(tag.id, for: visibleSelection) }
                    }
                }
            }
            if model.allTags.isEmpty {
                Text("Noch keine Tags")
            }
        }
    }

    /// Datumsfelder für den frei gewählten Zeitraum, erscheinen nur, wenn
    /// im Filtermenü „Eigener Zeitraum …" gewählt ist (Datumsfelder lassen
    /// sich nicht in ein Menü legen).
    private var customPeriodBar: some View {
        @Bindable var model = model
        return HStack(spacing: AppSpacing.m) {
            Image(systemName: "calendar").foregroundStyle(.secondary)
            DatePicker(
                "Von",
                selection: $model.filterCustomStart,
                in: ...model.filterCustomEnd,
                displayedComponents: .date
            )
            .accessibilityIdentifier("transactions-filter-from")
            DatePicker(
                "Bis",
                selection: $model.filterCustomEnd,
                in: model.filterCustomStart...,
                displayedComponents: .date
            )
            .accessibilityIdentifier("transactions-filter-through")
            Button {
                model.filterPeriod = .all
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Zeitraumfilter entfernen")
            .accessibilityLabel("Zeitraumfilter entfernen")
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Eigener Zeitraum")
    }

    private var filterMenu: some View {
        Menu {
            // Ein Picker im Menü ist bereits ein Untermenü, ein zusätzliches
            // `Menu` ergab „Kategorie ▸ Kategorie ▸ …".
            Picker("Kategorie", selection: $model.filterCategoryID) {
                Text("Alle Kategorien").tag(UUID?.none)
                ForEach(model.filterableCategories) { category in
                    Text(category.name).tag(UUID?.some(category.id))
                }
            }
            tagFilterMenu
            Picker("Konto", selection: $model.filterAccountID) {
                Text("Alle Konten").tag(UUID?.none)
                ForEach(model.filterableAccounts, id: \.id) { account in
                    Text(account.label).tag(UUID?.some(account.id))
                }
            }
            Picker("Zeitraum", selection: $model.filterPeriod) {
                ForEach(TransactionPeriodFilter.allCases) { period in
                    Text(period.displayName).tag(period)
                }
            }
            Picker("Status", selection: $model.filterStatus) {
                Text("Alle Status").tag(TransactionStatus?.none)
                ForEach(TransactionStatus.allCases, id: \.self) { status in
                    Text(status.displayName).tag(TransactionStatus?.some(status))
                }
            }
            if model.activeFilterCount > 0 {
                Divider()
                Button("Filter zurücksetzen") {
                    model.resetFilters()
                }
            }
        } label: {
            let activeCount = model.activeFilterCount
            Label(
                activeCount == 0 ? String(localized: "Filtern") : String(localized: "Filter (\(activeCount))"),
                systemImage: "line.3.horizontal.decrease.circle"
            )
        }
        .accessibilityLabel("Transaktionen filtern")
    }

    /// Tag-Filter (Roadmap #16): mehrere Tags wählbar, ANY-Semantik.
    private var tagFilterMenu: some View {
        Menu {
            ForEach(model.allTags) { tag in
                Button {
                    if model.filterTagIDs.contains(tag.id) {
                        model.filterTagIDs.remove(tag.id)
                    } else {
                        model.filterTagIDs.insert(tag.id)
                    }
                } label: {
                    HStack {
                        Circle().fill(tag.colorToken.color).frame(width: 8, height: 8)
                        Text(tag.name)
                        if model.filterTagIDs.contains(tag.id) {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            if !model.filterTagIDs.isEmpty {
                Divider()
                Picker("Übereinstimmung", selection: $model.tagFilterMode) {
                    ForEach(TagFilterMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Button("Tag-Filter zurücksetzen") {
                    model.filterTagIDs = []
                }
            }
        } label: {
            Label(
                model.filterTagIDs.isEmpty ? String(localized: "Tags") : String(localized: "Tags (\(model.filterTagIDs.count))"),
                systemImage: "tag"
            )
        }
        .disabled(model.allTags.isEmpty)
        .accessibilityLabel("Nach Tags filtern")
    }
}

/// MacUX-Audit (Inspector-Lag): Die Tabelle lebt in einem eigenen View-
/// Kontext. Vorher evaluierte `MacTransactionsContent.body` Table UND
/// Inspector-Inhalt in einer Observation-Kette, jeder Inspector-Toggle
/// oder Toolbar-Zustandswechsel baute die komplette Tabelle (mit allen
/// Zeilenzellen) während der Ausfahr-Animation neu. Jetzt enthält der
/// Body des Parents nur noch leichte Zustands-Views; SwiftUI überspringt
/// das Table-Child, wenn dessen Inputs unverändert sind.
private struct MacTransactionsTable: View {
    let model: TransactionsModel
    @Binding var selection: Set<Transaction.ID>
    /// Breite der Tabelle; schmal entfällt „Konto", damit der Betrag immer
    /// vollständig sichtbar bleibt.
    @State private var tableWidth: CGFloat = 1000

    static let accountColumnMinTableWidth: CGFloat = 620

    var body: some View {
        @Bindable var model = model
        Table(model.visibleTransactions, selection: $selection, sortOrder: $model.tableSortOrder) {
            TableColumn("Datum", value: \.displayDate) { txn in
                dateCell(txn)
            }
            .width(min: 84, ideal: 100, max: 150)

            TableColumn("Händler", value: \.effectiveMerchantName) { txn in
                merchantCell(txn)
            }
            .width(min: 110, ideal: 120)

            if tableWidth >= Self.accountColumnMinTableWidth {
                TableColumn("Konto") { txn in
                    accountCell(txn)
                }
                .width(min: 70, ideal: 130, max: 220)
            }

            TableColumn("Kategorie") { txn in
                withTransactionContextMenu(txn, categoryCell(txn))
            }
            .width(min: 100, ideal: 124, max: 240)

            TableColumn("Betrag", value: \.amountSortValue) { txn in
                amountCell(txn)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 108, ideal: 156, max: 208)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tableWidth = $0 }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 240
        } action: { _, nearEnd in
            guard nearEnd, let last = model.transactions.last else { return }
            Task { await model.loadMoreIfNeeded(for: last) }
        }
        .overlay(alignment: .bottom) {
            if model.isLoadingPage {
                ProgressView()
                    .padding(AppSpacing.s)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                (model.canLoadMore
                    ? Text("\(model.visibleTransactions.count) angezeigt · weitere Transaktionen verfügbar")
                    : Text("\(model.visibleTransactions.count) angezeigt"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.canLoadMore {
                    Button("Weitere laden") {
                        guard let last = model.transactions.last else { return }
                        Task { await model.loadMoreIfNeeded(for: last) }
                    }
                    .disabled(model.isLoadingPage)
                    .accessibilityLabel("Weitere Transaktionen für die aktuelle Filterung laden")
                }
            }
            .padding(AppSpacing.s)
            // Fußzeile als eigene Leiste: Ohne Hintergrund lag sie über der
            // letzten Tabellenzeile (vorher wegen des überhohen Inspector-
            // Containers gar nicht sichtbar).
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }

    private func dateCell(_ txn: Transaction) -> some View {
        withTransactionContextMenu(
            txn,
            Text(AppDateFormatter.weekdayDay(txn.displayDate))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        )
    }

    private func merchantCell(_ txn: Transaction) -> some View {
        withTransactionContextMenu(
            txn,
            HStack(spacing: 6) {
                Text(txn.effectiveMerchantName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .help(txn.effectiveMerchantName)
                    .strikethrough(isVoided(txn))
                    .opacity(isVoided(txn) ? 0.55 : 1)
                    .accessibilityIdentifier("transaction-row-\(txn.id.uuidString)")
                    // Der Händler bleibt lesbar; die Notiz weicht zuerst.
                    .layoutPriority(1)
                if let note = txn.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(note)
                        .accessibilityLabel("Notiz: \(note)")
                }
            }
        )
    }

    private func accountCell(_ txn: Transaction) -> some View {
        withTransactionContextMenu(
            txn,
            Text(model.accountLabelsByID[txn.accountID] ?? "–")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        )
    }

    /// WP-MacUX: Statischer Text statt interaktivem Menu pro Zeile,
    /// Menüs in jeder Tabellen-Zeile verursachen Scroll-Hitches. Die
    /// Kategorie-Änderung läuft über das Kontextmenü ( Rechtsklick).
    private func categoryCell(_ txn: Transaction) -> some View {
        let category = model.category(for: txn)
        return withTransactionContextMenu(
            txn,
            HStack(spacing: 6) {
                if let category {
                    IconTile(systemName: category.systemIconName, color: category.colorToken.color, size: 20)
                    Text(category.name)
                } else {
                    Text(Category.uncategorizedDisplayName)
                        .foregroundStyle(.secondary)
                }
            }
            // Gleiche Zeilenhöhe mit und ohne Kategorie-Symbol.
            .frame(minHeight: 20)
            .font(.callout)
            .lineLimit(1)
            .help(category?.name ?? Category.uncategorizedDisplayName)
        )
    }

    /// Stornierte und rückgängig gemachte Buchungen zählen in keiner
    /// Auswertung, in der Liste sind sie durchgestrichen und abgeblendet,
    /// sonst sähen sie aus wie eine doppelte Abbuchung.
    private func isVoided(_ txn: Transaction) -> Bool {
        !txn.status.isEffective
    }

    private func amountCell(_ txn: Transaction) -> some View {
        let voided = isVoided(txn)
        let pending = txn.status == .pending
        return withTransactionContextMenu(
            txn,
            HStack(spacing: 6) {
                if pending || voided {
                    ViewThatFits(in: .horizontal) {
                        Text(txn.status.displayName)
                            .fixedSize()
                        Image(systemName: pending ? "clock" : "xmark")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
                MoneyText(money: txn.amount, signed: true)
                    .strikethrough(voided)
                    .opacity(voided ? 0.55 : 1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(1)
            }
            .help(voided ? String(localized: "\(txn.status.displayName) (zählt nicht in Auswertungen)") : (pending ? String(localized: "Vorgemerkt") : ""))
            .accessibilityElement(children: .combine)
            .accessibilityValue(voided || pending ? txn.status.displayName : "")
        )
    }

    /// Context-Menü-Inhalt für eine Transaktion (Roadmap #166).
    private func transactionMenuItems(_ txn: Transaction) -> some View {
        Group {
            Menu("Kategorie") {
                Button("Ohne Kategorie") {
                    Task { await model.changeCategory(txn, to: nil) }
                }
                Button("Neue Kategorie …") {
                    model.categoryCreationTarget = .transaction(txn)
                }
                Divider()
                // Leaf-only: Hauptkategorien mit Unterkategorien
                // sind nur Gruppen; Hauptkategorien ohne Kinder sind direkt
                // wählbar statt hinter einem gleichnamigen Untermenü.
                ForEach(model.parentCategories) { parent in
                    let children = model.categories.filter { $0.parentID == parent.id }
                    if children.isEmpty {
                        Button(parent.name) {
                            Task { await model.changeCategory(txn, to: parent.id) }
                        }
                    } else {
                        Menu(parent.name) {
                            ForEach(children) { child in
                                Button(child.name) {
                                    Task { await model.changeCategory(txn, to: child.id) }
                                }
                            }
                        }
                    }
                }
            }

            Menu("Tags") {
                if model.allTags.isEmpty {
                    Text("Noch keine Tags")
                }
                ForEach(model.allTags) { tag in
                    Button {
                        Task { await model.toggleTag(tag.id, on: txn) }
                    } label: {
                        HStack {
                            Text(tag.name)
                            if (txn.tagIDs ?? []).contains(tag.id) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Button(txn.reviewed ? String(localized: "Als ungeprüft markieren") : String(localized: "Als geprüft markieren")) {
                Task { await model.toggleReviewed(txn, reviewed: !txn.reviewed) }
            }

            Button(txn.excludedFromAnalytics ? String(localized: "In Analyse einschließen") : String(localized: "Aus Analyse ausschließen")) {
                Task { await model.toggleExcluded(txn, excluded: !txn.excludedFromAnalytics) }
            }

            Divider()
            Menu("Typ") {
                // Nur Typen, die zum Vorzeichen passen (CashflowPolicy): Eine
                // Erstattung ist ein Zahlungseingang, der Ausgaben mindert.
                ForEach(CashflowPolicy.shared.manualKindOptions(for: txn.amount), id: \.self) { kind in
                    Button(Self.manualKindTitle(kind)) { Task { await model.setManualKind(kind, on: txn) } }
                }
                Divider()
                Button("Erkennung wiederherstellen") { Task { await model.setManualKind(nil, on: txn) } }
            }
            cashWithdrawalMenuItems(txn)
            if model.canDeleteManually(txn) {
                Divider()
                if model.canEditManually(txn) {
                    Button("Bearbeiten …") { model.transactionPendingEdit = txn }
                }
                Button("Löschen …", role: .destructive) { model.transactionPendingDeletion = txn }
            }
        }
    }

    /// Bargeldabhebung: Ausgabe eines anderen Kontos als Transfer ins
    /// Bargeldkonto buchen (Gegenbuchung +Betrag).
    /// Menü-Bezeichnungen der manuellen Typen (kürzer als `displayName`).
    private static func manualKindTitle(_ kind: TransactionKind) -> String {
        switch kind {
        case .purchase: String(localized: "Ausgabe")
        case .income: String(localized: "Einnahme")
        case .refund: String(localized: "Erstattung")
        case .transfer: String(localized: "Transfer")
        case .fee, .cashback, .unknown: kind.displayName
        }
    }

    @ViewBuilder
    private func cashWithdrawalMenuItems(_ txn: Transaction) -> some View {
        let targets = model.cashAccounts.filter { $0.id != txn.accountID }
        // Ein Transfer hat bereits seine Gegenbuchung.
        if txn.amount.isNegative, txn.kind != .transfer, !targets.isEmpty {
            if targets.count == 1, let cash = targets.first {
                Button("Als Abhebung in „\(cash.name)“ gutschreiben") {
                    Task { await model.mirrorCashWithdrawal(txn, into: cash) }
                }
            } else {
                Menu("Als Abhebung gutschreiben") {
                    ForEach(targets) { cash in
                        Button(cash.name) { Task { await model.mirrorCashWithdrawal(txn, into: cash) } }
                    }
                }
            }
        }
    }

    /// Rechtsklick auf eine Zeile der Auswahl wirkt auf die ganze Auswahl
    /// (wie im Finder); auf eine andere Zeile nur auf diese.
    private func withTransactionContextMenu<V: View>(_ txn: Transaction, _ content: V) -> some View {
        content.contextMenu {
            let visibleSelection = selection.intersection(model.visibleTransactions.map(\.id))
            if visibleSelection.count > 1, visibleSelection.contains(txn.id) {
                selectionMenuItems(visibleSelection)
            } else {
                transactionMenuItems(txn)
            }
        }
    }

    @ViewBuilder
    private func selectionMenuItems(_ ids: Set<Transaction.ID>) -> some View {
        Text("\(ids.count) Transaktionen")
        Menu("Kategorie") {
            Button("Ohne Kategorie") { Task { await model.bulkChangeCategory(nil, for: ids) } }
            Button("Neue Kategorie …") { model.categoryCreationTarget = .selection(ids) }
            Divider()
            ForEach(model.parentCategories) { parent in
                let children = model.categories.filter { $0.parentID == parent.id }
                if children.isEmpty {
                    Button(parent.name) { Task { await model.bulkChangeCategory(parent.id, for: ids) } }
                } else {
                    Menu(parent.name) {
                        ForEach(children) { child in
                            Button(child.name) { Task { await model.bulkChangeCategory(child.id, for: ids) } }
                        }
                    }
                }
            }
        }
        Menu("Tags") {
            if model.allTags.isEmpty { Text("Noch keine Tags") }
            Menu("Hinzufügen") {
                ForEach(model.allTags) { tag in
                    Button(tag.name) { Task { await model.bulkAddTag(tag.id, for: ids) } }
                }
            }
            Menu("Entfernen") {
                ForEach(model.allTags) { tag in
                    Button(tag.name) { Task { await model.bulkRemoveTag(tag.id, for: ids) } }
                }
            }
        }
        Button("Als geprüft markieren") { Task { await model.bulkToggleReviewed(true, for: ids) } }
        Button("Als ungeprüft markieren") { Task { await model.bulkToggleReviewed(false, for: ids) } }
        Divider()
        Button("Aus Analyse ausschließen") { Task { await model.bulkExclude(true, for: ids) } }
        Button("In Analyse einschließen") { Task { await model.bulkExclude(false, for: ids) } }
        if !model.manuallyDeletable(in: ids).isEmpty {
            Divider()
            Button("Manuelle Transaktionen löschen …", role: .destructive) { model.requestDeletion(ofSelection: ids) }
        }
    }
}

/// MacUX-Audit (Inspector-Lag): Inspector-Inhalt in eigenem View-Kontext,
/// der Aufbau des Detail-Formulars (oder der Bulk-Summary) invalidiert
/// nicht mehr den Screen-Body, und Privacy-Wechsel wirken nur hier und
/// in den MoneyText-Zellen.
///
/// Runde 2 („jede Zeile wird einzeln verschoben"): Der komplette Form-
/// Aufbau (8 Sections, Picker, Menüs) lief SYNCHRON beim Start der
/// Ausfahr-Animation und blockierte die ersten Animationsframes, die
/// Tabelle schob ihre Zeilen dadurch ruckartig-staffelnd. Der Content
/// wird jetzt erst nach dem Animationsfenster gebaut; die Pane zeigt
/// währenddessen einen leichten Placeholder. Bei Auswahlwechsel im
/// offenen Inspector wird sofort gewechselt (keine Verzögerung).
private struct TransactionInspectorPane: View {
    let model: TransactionsModel
    let dependencies: AppDependencies
    let selection: Set<Transaction.ID>
    let isPresented: Bool

    @State private var showsContent = false
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        Group {
            if showsContent {
                content
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Die Pane existiert nur im geöffneten Zustand (fester HStack statt
        // `.inspector`), daher baut `.task` den Inhalt nach einem kurzen
        // Frame-Fenster auf, ein `onChange(of: isPresented)` würde nie
        // feuern und den Platzhalter endlos stehen lassen.
        .task {
            try? await Task.sleep(for: .milliseconds(120))
            showsContent = true
        }
    }

    @ViewBuilder
    private var content: some View {
        if selection.count > 1 {
            // WP23 (§168): Mehrfachauswahl zeigt eine Bulk-Summary statt
            // einer einzelnen zufälligen Transaktion.
            multiSelectionSummary
        } else if let id = selection.first, model.transaction(withID: id) != nil {
            // Aktionsfehler stehen bereits im Kopf der Liste.
            TransactionDetailView(model: model, transactionID: id, dependencies: dependencies, showsActionError: false)
        } else if let id = selection.first, model.focusingTransactionID == id {
            // Deep-Link-Ziel wird gerade nachgeladen.
            LoadingStateView()
        } else {
            ContentUnavailableView(
                "Keine Auswahl",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Wähle eine Transaktion aus, um Details zu sehen.")
            )
        }
    }

    /// WP23 (§168): Bulk-Zusammenfassung der Mehrfachauswahl.
    private var multiSelectionSummary: some View {
        let byID = Dictionary(uniqueKeysWithValues: model.transactions.map { ($0.id, $0) })
        let selected = selection.compactMap { byID[$0] }
        // Summen je Währung, ohne Umrechnung werden Währungen nie addiert.
        let totals = Dictionary(grouping: selected.filter { $0.status.isEffective }, by: \.amount.currency)
            .mapValues { $0.reduce(Decimal(0)) { $0 + $1.amount.amount } }
            .sorted { $0.key.rawValue < $1.key.rawValue }
        return VStack(alignment: .leading, spacing: AppSpacing.m) {
            Label(
                selected.count == 1 ? String(localized: "1 Transaktion ausgewählt") : String(localized: "\(selected.count) Transaktionen ausgewählt"),
                systemImage: "checklist"
            )
            .font(.headline)

            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                (totals.count > 1 ? Text("Summen der Auswahl je Währung") : Text("Summe der Auswahl"))
                    .eyebrowStyle()
                ForEach(totals, id: \.key) { currency, total in
                    Text(PrivacyAwareMoney.decimalString(total, currency: currency, privacy: privacyState))
                        .font(AppTypography.largeMetric)
                        .monospacedDigit()
                }
            }

            Text("Bulk-Aktionen (Kategorie, Tags, Prüfstatus) findest du in der Toolbar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(AppSpacing.m)
    }
}

#else

private struct MobileTransactionsContent: View {
    private let dependencies: AppDependencies
    @State private var model: TransactionsModel
    @State private var activeSheet: MobileTransactionSheet?
    @FocusState private var isSearchFocused: Bool
    @Environment(PrivacyPresentationState.self) private var privacyState

    private enum MobileTransactionSheet: Identifiable {
        case addTransaction
        case addDataSource
        case filters
        case reviewQueue
        case transaction(UUID)
        var id: String {
            switch self {
            case .addTransaction: "addTransaction"
            case .addDataSource: "addDataSource"
            case .filters: "filters"
            case .reviewQueue: "reviewQueue"
            case .transaction(let id): "transaction-\(id)"
            }
        }
    }

    /// WP24: Ausstehende Palette-Route (Transaktion/Tag), konsumiert beim
    /// ersten Aufbau der Ansicht.
    var pendingRoute: Binding<PaletteRoute?>
    let reviewCount: Int?
    let presentation: TransactionsView.Presentation

    init(
        dependencies: AppDependencies,
        pendingRoute: Binding<PaletteRoute?>,
        reviewCount: Int?,
        presentation: TransactionsView.Presentation
    ) {
        self.dependencies = dependencies
        _model = State(initialValue: TransactionsModel(dependencies: dependencies))
        self.pendingRoute = pendingRoute
        self.reviewCount = reviewCount
        self.presentation = presentation
    }

    private var isSearchTab: Bool { presentation == .search }

    var body: some View {
        mobileContent
            // Suchen läuft über den eigenen Such-Tab (iOS 26); die Liste
            // selbst bleibt frei von einem dauerhaften Suchfeld.
            .modifier(MobileTransactionSearch(model: model, isEnabled: isSearchTab))
            .toolbar { mobileToolbar }
            .manualTransactionPresenter(model, dependencies: dependencies)
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .addTransaction:
                    AddTransactionSheet(dependencies: dependencies) {
                        Task { await model.refresh() }
                    }
                case .filters:
                    MobileTransactionsFilterSheet(model: model)
                case .addDataSource:
                    AddDataSourceView(dependencies: dependencies) { activeSheet = nil }
                case .reviewQueue:
                    ReviewQueueView(dependencies: dependencies, showsDismissButton: true)
                case .transaction(let id):
                    TransactionDetailSheet(transactionID: id, dependencies: dependencies)
                }
            }
            // Klassischer großer Titel: Er wandert beim Scrollen in die
            // Leiste. `.inlineLarge` blieb bei dieser Liste dauerhaft groß.
            .navigationTitle(isSearchTab ? String(localized: "Suche") : String(localized: "Transaktionen"))
            .toolbarTitleDisplayMode(.large)
            .task(id: model.dataRevision) {
                await model.refresh()
                consumePendingRoute()
            }
            .onChange(of: pendingRoute.wrappedValue) { _, route in
                guard route != nil else { return }
                consumePendingRoute()
            }
            // Am Wurzel-View, nicht an der Liste: Im Such-Tab entsteht die
            // Liste erst mit dem ersten Zeichen.
            .onChange(of: model.searchText) { _, _ in
                model.searchTextChanged()
            }
            .onChange(of: model.selectedSort) { _, _ in
                model.filterChanged()
            }
            .onChange(of: model.filterCategoryID) { _, _ in
                model.filterChanged()
            }
    }

    /// Such-Tab ohne Suchbegriff und Filter: Hinweis statt der ganzen Liste,
    /// die im Transaktionen-Tab steht.
    private var showsSearchPrompt: Bool {
        isSearchTab && model.searchText.trimmingCharacters(in: .whitespaces).isEmpty && model.activeFilterCount == 0
    }

    private var mobileContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let scope = model.inheritedAnalyticsScope {
                Text(scope.summary).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                Button("Analysefilter entfernen") { model.setMonthFilter(nil) }
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
            } else if let title = model.monthFilterTitle {
                HStack {
                    Label(title, systemImage: "calendar")
                    Spacer()
                    Button("Monatsfilter entfernen") { model.setMonthFilter(nil) }
                }
                .font(.callout)
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
            }
            if showsSearchPrompt, model.hasNoTransactionsAtAll {
                EmptyStateView(
                    title: String(localized: "Noch nichts zu durchsuchen"),
                    message: String(localized: "Sobald Transaktionen da sind, findest du sie hier."),
                    systemImage: "magnifyingglass"
                )
            } else if showsSearchPrompt {
                searchSuggestions
            } else {
                mobileListContent
            }
        }
    }

    private var mobileListContent: some View {
        Group {
            switch ScreenState(load: model.loadState, hasContent: !model.visibleTransactions.isEmpty) {
            case .failed(let errorMessage):
                withActiveFilters {
                    ErrorStateView(message: errorMessage) {
                        Task { await model.refresh() }
                    }
                }
            case .loading:
                withActiveFilters { LoadingStateView() }
            case .empty:
                withActiveFilters { emptyState }
            case .content:
                transactionList
            }
        }
    }

    /// Im Such-Tab stehen die gesetzten Filter auch ohne Treffer, beim Laden
    /// und nach einem Fehler da: Sie sind der Weg zurück.
    private func withActiveFilters<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if isSearchTab, model.activeFilterCount > 0 {
                filterChips
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                    .padding(.top, AppSpacing.m)
            }
            content()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearchTab {
            let query = model.searchText.trimmingCharacters(in: .whitespaces)
            EmptyStateView(
                title: String(localized: "Keine Treffer"),
                message: noResultsMessage(query: query),
                systemImage: "magnifyingglass"
            ) {
                if model.activeFilterCount > 0 {
                    Button { model.resetFilters() } label: {
                        PlainLinkLabel(title: String(localized: "Filter zurücksetzen"))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("search-reset-filters")
                }
            }
        } else {
            EmptyStateView(
                title: String(localized: "Noch keine Transaktionen"),
                message: String(localized: "Verbinde eine Datenquelle oder erfasse die erste Transaktion."),
                systemImage: "list.bullet.rectangle"
            ) {
                Button("Daten hinzufügen") { activeSheet = .addDataSource }
                    .primaryActionStyle()
                Button("Transaktion erfassen") { activeSheet = .addTransaction }
                    .secondaryActionStyle()
            }
        }
    }

    private func noResultsMessage(query: String) -> String {
        if !query.isEmpty {
            return model.activeFilterCount > 0
                ? String(localized: "Mit diesen Filtern gibt es keine Transaktion zu „\(query)“.")
                : String(localized: "Keine Treffer für „\(query)“.")
        }
        if model.activeFilters == [.status(.pending)] {
            return String(localized: "Gerade ist keine Transaktion vorgemerkt.")
        }
        return String(localized: "Zu diesen Filtern gibt es keine Transaktionen.")
    }

    private var mobileToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !isSearchTab {
                Button {
                    activeSheet = .addTransaction
                } label: {
                    Label("Neue Transaktion", systemImage: "plus")
                }
                .accessibilityLabel("Neue Transaktion erfassen")
                .accessibilityIdentifier("transaction-add-button")
            }

            // Filtern und Sortieren gehört zur Suche; die Liste bleibt ein Verlauf.
            if isSearchTab {
                Button {
                    activeSheet = .filters
                } label: {
                    // Gefülltes Symbol statt Punkt: Den schnitt die Leiste ab.
                    Label("Filtern & Sortieren", systemImage: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Filter und Sortierung öffnen")
            }

            Menu {
                // Im Menü statt als vierter Knopf: Sonst bleibt neben den
                // Aktionen kein Platz für den Titel.
                PrivacyToggleToolbarButton()

                Button {
                    activeSheet = .reviewQueue
                } label: {
                    if let reviewCount, reviewCount > 0 {
                        Label("Prüfen (\(reviewCount))", systemImage: "checkmark.circle")
                    } else {
                        Label("Prüfen", systemImage: "checkmark.circle")
                    }
                }
                .accessibilityLabel(reviewCount.map { String(localized: "Prüfliste öffnen, \($0) offen") } ?? String(localized: "Prüfliste öffnen"))
                .accessibilityIdentifier("transaction-review-queue-button")

                // Nur, wenn es etwas rückzunehmen gibt, und mit dem Namen der
                // Aktion: Ausgegraute Dauereinträge wirken auf iOS wie Mac-Menüs.
                if model.canUndo || model.canRedo {
                    Divider()
                }
                if model.canUndo {
                    Button {
                        Task { await model.undo() }
                    } label: {
                        Label(
                            model.undoActionName.map { String(localized: "„\($0)“ rückgängig") } ?? String(localized: "Rückgängig"),
                            systemImage: "arrow.uturn.backward"
                        )
                    }
                    .accessibilityIdentifier("transaction-undo-button")
                }
                if model.canRedo {
                    Button {
                        Task { await model.redo() }
                    } label: {
                        Label(
                            model.redoActionName.map { String(localized: "„\($0)“ wiederholen") } ?? String(localized: "Wiederholen"),
                            systemImage: "arrow.uturn.forward"
                        )
                    }
                    .accessibilityIdentifier("transaction-redo-button")
                }
            } label: {
                Label("Weitere Aktionen", systemImage: "ellipsis.circle")
            }
            .accessibilityLabel("Weitere Aktionen")
            .accessibilityIdentifier("transaction-more-actions-button")
        }
    }

    private var hasActiveFilters: Bool {
        model.activeFilterCount > 0
            || model.selectedSort != .dateDescending
    }

    private func consumePendingRoute() {
        guard let route = TransactionsView.takeOwnedRoute(from: pendingRoute) else { return }
        switch route {
        case .transaction(let id):
            activeSheet = .transaction(id)
        case .tag(let id):
            model.searchText = ""
            model.setMonthFilter(nil)
            model.resetFilters()
            model.filterTagIDs = [id]
            model.tagFilterMode = .any
        case .transactionsMonth(let interval):
            model.setMonthFilter(interval)
        case .transactionsScope(let scope):
            model.setAnalyticsScope(scope)
        case .reviewQueue:
            activeSheet = .reviewQueue
        default:
            break
        }
    }

    /// Nach Datum sortiert gliedert die Liste nach Tagen; bei Sortierung nach
    /// Betrag stünde derselbe Tag mehrfach da, dann bleibt es eine Gruppe.
    private var groupsByDay: Bool {
        model.selectedSort == .dateDescending || model.selectedSort == .dateAscending
    }

    private var transactionList: some View {
        List {
            if isSearchTab {
                searchResultHeader
            }
            if groupsByDay {
                ForEach(TransactionDaySection.sections(model.visibleTransactions, hasMore: model.canLoadMore)) { section in
                    Section {
                        ForEach(section.transactions) { txn in
                            transactionLink(txn, showsDate: false)
                        }
                    } header: {
                        dayHeader(section)
                    }
                }
            } else {
                ForEach(model.visibleTransactions) { txn in
                    transactionLink(txn, showsDate: true)
                }
            }
        }
        // Wie die Übersicht: freie Fläche ohne Karten und Trennlinien,
        // Tagesüberschrift mit Summe darüber, keine Pfeile je Zeile.
        .listStyle(.plain)
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .background(AppPalette.plainCanvas)
        .navigationLinkIndicatorVisibility(.hidden)
        .overlay(alignment: .bottom) {
            if model.isLoadingPage {
                ProgressView()
                    .padding(AppSpacing.s)
            }
        }
        .navigationDestination(for: UUID.self) { id in
            MobileTransactionDetailDestination(model: model, transactionID: id, dependencies: dependencies)
        }
        // Wie Übersicht und Konten: Herunterziehen holt auch neue Umsätze
        // von den Banken, nicht nur den iCloud-Stand.
        .syncRefreshable(includingBanks: true) { await model.refresh() }
    }

    private func dayHeader(_ section: TransactionDaySection) -> some View {
        PlainAdaptiveRow {
            Text(TransactionDaySection.title(for: section.day, compact: true))
                .font(.subheadline.weight(.semibold))
                // Feste Farben: `.secondary` wäre im Abschnittskopf doppelt gedämpft.
                .foregroundStyle(Color(uiColor: .label))
        } trailing: {
            let totals = section.headerTotals
            if !totals.isEmpty {
                // Je Währung eine Summe; nie ohne Umrechnung addiert.
                Text("Summe \(totalsText(totals))")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                    .accessibilityLabel(String(localized: "Tagessumme \(totals.map { PrivacyAwareMoney.accessibilityLabel($0, privacy: privacyState, signed: true) }.joined(separator: ", "))"))
            }
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func totalsText(_ totals: [Money]) -> String {
        totals.map { total in
            total.amount > 0
                ? PrivacyAwareMoney.signed(total, privacy: privacyState)
                : PrivacyAwareMoney.string(total, privacy: privacyState)
        }
        .joined(separator: " · ")
    }

    // MARK: Suche

    /// Aktive Filter als entfernbare Chips und – sobald alle Treffer geladen
    /// sind – Anzahl und Summe: Die Suche beantwortet „wie viel bei …?“.
    @ViewBuilder
    private var searchResultHeader: some View {
        let hasFilters = model.activeFilterCount > 0
        let results = model.visibleTransactions
        if hasFilters || (!model.canLoadMore && !results.isEmpty) {
            Section {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    if !model.canLoadMore, !results.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            Text(results.count == 1
                                 ? String(localized: "1 Transaktion")
                                 : String(localized: "\(results.count) Transaktionen"))
                                .font(AppTypography.rowTitle)
                            Spacer(minLength: AppSpacing.s)
                            Text(totalsText(TransactionDaySection.totals(of: results)))
                                .amountStyle(.title3.weight(.semibold))
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if hasFilters { filterChips }
                }
                .padding(.vertical, 4)
                .listRowSeparator(.hidden)
            }
            .listSectionSeparator(.hidden)
        }
    }

    /// Jeder gesetzte Filter als Chip mit Kreuz; der Kategoriefilter trägt
    /// die Farbe der Kategorie.
    private var filterChips: some View {
        FlowLayout(spacing: 6) {
            ForEach(model.activeFilters, id: \.self) { filter in
                let title = model.title(for: filter)
                let category = filterCategory(filter)
                Button { model.clearFilter(filter) } label: {
                    HStack(spacing: 4) {
                        if let category { CategoryDot(category: category) }
                        Text(title)
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill((category?.colorToken.pastel ?? Color.accentColor).opacity(0.2)))
                    .foregroundStyle(category == nil ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Filter entfernen: \(title)"))
            }
        }
    }

    private func filterCategory(_ filter: TransactionActiveFilter) -> Category? {
        guard case .category(let id) = filter else { return nil }
        return model.categoriesByID[id]
    }

    /// Such-Tab ohne Eingabe: Abkürzungen statt einer Anleitung.
    private var searchSuggestions: some View {
        List {
            let merchants = model.frequentMerchantNames
            if !merchants.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: AppSpacing.s) {
                            ForEach(merchants, id: \.self) { name in
                                Button {
                                    model.searchText = name
                                } label: {
                                    categoryChipLabel(name, category: model.merchantCategory(name))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(String(localized: "Nach \(name) suchen"))
                            }
                        }
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.vertical, AppSpacing.xs)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                } header: {
                    PlainSectionHeader(String(localized: "Häufige Händler"))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }
            let categories = model.frequentCategories
            if !categories.isEmpty {
                Section {
                    FlowLayout(spacing: 8) {
                        ForEach(categories) { category in
                            Button {
                                model.filterCategoryID = category.id
                            } label: {
                                categoryChipLabel(category.name, category: category)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
                } header: {
                    PlainSectionHeader(String(localized: "Kategorien"))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }
            Section {
                FlowLayout(spacing: 8) {
                    suggestionChip(String(localized: "Vorgemerkt"), systemImage: "clock") {
                        model.filterStatus = .pending
                    }
                    suggestionChip(TransactionPeriodFilter.thisMonth.displayName, systemImage: "calendar") {
                        model.filterPeriod = .thisMonth
                    }
                    suggestionChip(TransactionPeriodFilter.lastMonth.displayName, systemImage: "calendar") {
                        model.filterPeriod = .lastMonth
                    }
                }
                .padding(.vertical, 6)
                .listRowSeparator(.hidden)
            } header: {
                PlainSectionHeader(String(localized: "Schnellfilter"))
                    .foregroundStyle(.primary)
                    .textCase(nil)
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(AppPalette.plainCanvas)
    }

    /// Händler und Kategorien in der Farbe ihrer Kategorie, wie in allen Listen.
    private func categoryChipLabel(_ title: String, category: Category?) -> some View {
        HStack(spacing: 6) {
            CategoryDot(category: category)
            Text(title)
                .foregroundStyle(.primary)
        }
        .font(.subheadline.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(CategoryColorToken.areaColor(for: category).opacity(0.2)))
    }

    private func suggestionChip(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                Text(title)
                    .foregroundStyle(.primary)
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(AppPalette.sunken))
        }
        .buttonStyle(.plain)
    }

    private func transactionLink(_ txn: Transaction, showsDate: Bool) -> some View {
        NavigationLink(value: txn.id) {
            TransactionRowView(transaction: txn, category: model.category(for: txn), showsDate: showsDate)
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .onAppear {
                    Task { await model.loadMoreIfNeeded(for: txn) }
                }
        }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 0, leading: AppLayout.pageHorizontalPadding, bottom: 0, trailing: AppLayout.pageHorizontalPadding))
        .contextMenu {
            categoryContextMenu(for: txn)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                Task { await model.changeCategory(txn, to: nil) }
            } label: {
                Label("Kategorie entfernen", systemImage: "tag.slash")
            }
            .tint(.secondary)

            Menu {
                // WP12: Leaf-only Zuweisung (Parents = aggregation-only).
                ForEach(model.assignableCategories) { category in
                    Button(category.name) {
                        Task { await model.changeCategory(txn, to: category.id) }
                    }
                }
                Divider()
                Button("Neue Kategorie …") {
                    model.categoryCreationTarget = .transaction(txn)
                }
            } label: {
                Label("Kategorie ändern", systemImage: "tag")
            }
            .tint(.accentColor)
        }
    }

    @ViewBuilder
    private func categoryContextMenu(for txn: Transaction) -> some View {
        Menu {
            Picker("Kategorie", selection: Binding(
                get: { txn.categoryID },
                set: { newValue in
                    Task { await model.changeCategory(txn, to: newValue) }
                }
            )) {
                Text("Ohne Kategorie").tag(UUID?.none)
                // WP12: Leaf-only Zuweisung (Parents = aggregation-only).
                ForEach(model.assignableCategories) { category in
                    Text(category.name).tag(UUID?.some(category.id))
                }
            }
            Divider()
            Button("Neue Kategorie …") {
                model.categoryCreationTarget = .transaction(txn)
            }
        } label: {
            Label("Kategorie ändern", systemImage: "tag")
        }
    }

}

/// Suchfeld nur im Such-Tab, dort dauerhaft sichtbar: Mit der
/// Standardplatzierung blieb es eingeklappt, bis man die Liste herunterzog
/// oder den Tab ein zweites Mal antippte.
private struct MobileTransactionSearch: ViewModifier {
    @Bindable var model: TransactionsModel
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.searchable(
                text: $model.searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text("Händler oder Beschreibung")
            )
        } else {
            content
        }
    }
}

/// iOS: Detailziel der Liste. Hält die Buchung im Model gebunden, damit
/// ein Neuladen (nur erste Seite) sie nicht aus der Liste nimmt, und kehrt
/// zur Liste zurück, sobald sie gelöscht wurde.
private struct MobileTransactionDetailDestination: View {
    let model: TransactionsModel
    let transactionID: Transaction.ID
    let dependencies: AppDependencies
    @Environment(\.dismiss) private var dismiss
    @State private var isResolving = true

    var body: some View {
        Group {
            if isResolving, model.transaction(withID: transactionID) == nil, !model.wasDeleted(transactionID) {
                // Wird nach einem Neuladen gerade wieder angehängt.
                LoadingStateView()
            } else {
                TransactionDetailView(
                    model: model,
                    transactionID: transactionID,
                    dependencies: dependencies,
                    onDeleted: { dismiss() }
                )
            }
        }
        .task {
            isResolving = true
            defer { isResolving = false }
            await model.keepResolvable(transactionID: transactionID)
        }
        .onDisappear { model.unpin(transactionID: transactionID) }
    }
}

#endif


private struct MobileTransactionsFilterSheet: View {
    @Bindable var model: TransactionsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Sortierung") {
                    Picker("Reihenfolge", selection: $model.selectedSort) {
                        ForEach(TransactionSortOrder.allCases, id: \.self) { order in
                            Text(order.displayName).tag(order)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section("Kategorie") {
                    Picker("Kategorie", selection: $model.filterCategoryID) {
                        Text("Alle Kategorien").tag(UUID?.none)
                        ForEach(model.filterableCategories) { category in
                            Text(category.name).tag(UUID?.some(category.id))
                        }
                    }
                }
                Section("Konto, Zeitraum, Status") {
                    Picker("Konto", selection: $model.filterAccountID) {
                        Text("Alle Konten").tag(UUID?.none)
                        ForEach(model.filterableAccounts, id: \.id) { account in
                            Text(account.label).tag(UUID?.some(account.id))
                        }
                    }
                    Picker("Zeitraum", selection: $model.filterPeriod) {
                        ForEach(TransactionPeriodFilter.allCases) { period in
                            Text(period.displayName).tag(period)
                        }
                    }
                    if model.filterPeriod == .custom {
                        DatePicker("Von", selection: $model.filterCustomStart, in: ...model.filterCustomEnd, displayedComponents: .date)
                        DatePicker("Bis", selection: $model.filterCustomEnd, in: model.filterCustomStart..., displayedComponents: .date)
                    }
                    Picker("Status", selection: $model.filterStatus) {
                        Text("Alle Status").tag(TransactionStatus?.none)
                        ForEach(TransactionStatus.allCases, id: \.self) { status in
                            Text(status.displayName).tag(TransactionStatus?.some(status))
                        }
                    }
                }
                Section("Tags") {
                    if !model.filterTagIDs.isEmpty {
                        Picker("Übereinstimmung", selection: $model.tagFilterMode) {
                            ForEach(TagFilterMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
            .labelsHidden()
                    }
                    if model.allTags.isEmpty {
                        Text("Noch keine Tags").foregroundStyle(.secondary)
                    } else {
                        ForEach(model.allTags) { tag in
                            Button {
                                if model.filterTagIDs.contains(tag.id) {
                                    model.filterTagIDs.remove(tag.id)
                                } else {
                                    model.filterTagIDs.insert(tag.id)
                                }
                            } label: {
                                HStack {
                                    Circle().fill(tag.colorToken.color).frame(width: 8, height: 8)
                                    Text(tag.name)
                                    Spacer()
                                    if model.filterTagIDs.contains(tag.id) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .financeFormStyle()
            // Kurz, damit er neben „Zurücksetzen“ und „Fertig“ passt.
            .navigationTitle("Filter")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if model.activeFilterCount > 0 || model.selectedSort != .dateDescending {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Zurücksetzen") {
                            model.selectedSort = .dateDescending
                            model.resetFilters()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

#if DEBUG
#Preview("Transaktionen") {
    NavigationStack {
        TransactionsView(
            dependencies: PreviewDependencies.dependencies(),
            pendingRoute: .constant(nil)
        )
    }
    .environment(PrivacyPresentationState())
}
#endif
