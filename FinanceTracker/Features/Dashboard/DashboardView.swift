import Charts
import SwiftUI

struct DashboardView: View {
    let dependencies: AppDependencies
    /// Roadmap #79: „Alle anzeigen": Navigation zur Transaktionsliste.
    var onShowAllTransactions: (() -> Void)?
    var onShowBudgets: (() -> Void)?
    var onShowRecurring: (() -> Void)?
    var onShowAccounts: (() -> Void)?
    /// iOS: Einstellungen aus der Übersicht öffnen (kein eigener Tab).
    var onShowSettings: (() -> Void)?
    @State private var model: DashboardModel
    @Environment(PrivacyPresentationState.self) private var privacyState

    /// Eine einzige Sheet-Quelle (item-basiert) statt mehrerer
    /// isPresented-Sheets: Verhindert leere Ghost-Sheets (macOS 26)
    /// und garantiert, dass jeder Sheet-Inhalt gültige Daten hat.
    private enum ActiveSheet: Identifiable {
        case day(Date)
        case categoryDrilldown(id: UUID?, name: String, interval: DateInterval, currency: CurrencyCode)
        case addDataSource
        case addTransaction
        case reviewQueue
        case transactionDetail(Transaction.ID)
        /// Fehlgeschlagene Zeilen des letzten Imports; dasselbe Sheet und
        /// Model wie im Import-Verlauf.
        case importIssues(batchID: UUID, subtitle: String, model: ImportModel)

        var id: String {
            switch self {
            case .day(let date): "day-\(date.timeIntervalSinceReferenceDate)"
            case .categoryDrilldown(let id, _, _, _): "drilldown-\(id?.uuidString ?? "uncategorized")"
            case .addDataSource: "add-data-source"
            case .addTransaction: "add-transaction"
            case .reviewQueue: "review"
            case .transactionDetail(let id): "txn-\(id.uuidString)"
            case .importIssues(let batchID, _, _): "import-issues-\(batchID.uuidString)"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    #if os(iOS)
    /// Ziehen zum Abrufen zeichnet seinen Tropfen anstelle des Monatstitels.
    @State private var pullIndicator = PullRefreshIndicator()
    #endif

    init(
        dependencies: AppDependencies,
        model: DashboardModel? = nil,
        onShowAllTransactions: (() -> Void)? = nil,
        onShowBudgets: (() -> Void)? = nil,
        onShowRecurring: (() -> Void)? = nil,
        onShowAccounts: (() -> Void)? = nil,
        onShowSettings: (() -> Void)? = nil
    ) {
        self.dependencies = dependencies
        self.onShowAllTransactions = onShowAllTransactions
        self.onShowBudgets = onShowBudgets
        self.onShowRecurring = onShowRecurring
        self.onShowAccounts = onShowAccounts
        self.onShowSettings = onShowSettings
        _model = State(initialValue: model ?? DashboardModel(dependencies: dependencies))
    }

    var body: some View {
        Group {
            // AGENTS #37: Spinner, Fehlerseite, leer oder Inhalt aus EINER
            // Regel; der erste Start ohne Buchungen ist geladener Inhalt.
            switch DashboardScreen(load: model.loadState, snapshot: model.snapshot, hasAnyTransactions: model.hasAnyTransactions) {
            case .loading:
                LoadingStateView()
            case .failed(let errorMessage):
                ErrorStateView(message: errorMessage) {
                    Task { await model.load() }
                }
            case .firstRun:
                firstRunContent
                    .accessibilityIdentifier("screen-ready-dashboard")
            case .dashboard(let snapshot):
                // Lade-/Fehlerzustand, Toolbar, Sheets und Routing bleiben
                // gemeinsam; alle Installationen verwenden dieselbe
                // kanonische Dashboard-Gestaltung.
                dashboardContent(snapshot) {
                    BentoDashboardContent(
                        model: model,
                        snapshot: snapshot,
                        statusHeader: AnyView(sharedStatusHeader(snapshot)),
                        onShowAllTransactions: $0,
                        onOpenCategory: $1,
                        onOpenReviewQueue: $2,
                        onOpenTransaction: $3,
                        onOpenDay: { activeSheet = .day($0) },
                        onShowBudgets: onShowBudgets,
                        onShowRecurring: onShowRecurring,
                        onShowAccounts: onShowAccounts,
                        bankRefreshStatus: bankRefreshStatus,
                        onBankRefreshStatusShown: { bankSync.dismissSummary() }
                    )
                }
                .accessibilityIdentifier("screen-ready-dashboard")
            case .empty:
                EmptyStateView(
                    title: String(localized: "Noch keine Daten"),
                    message: String(localized: "Sobald Transaktionen vorhanden sind, erscheint hier deine Übersicht."),
                    systemImage: "chart.bar.doc.horizontal"
                )
                .accessibilityIdentifier("screen-ready-dashboard")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            // Ohne Übersicht (erster Start, noch keine Buchungen) gibt es
            // keinen Status-Kopf: Das Ergebnis eines Abrufs steht dann hier.
            if !showsDashboardContent, let summary = visibleBankSyncSummary {
                bankSyncNotice(summary)
                    .padding(.horizontal, AppSpacing.l)
                    .padding(.top, AppSpacing.m)
            }
            // Neuladen fehlgeschlagen, alte Zahlen bleiben stehen: Hinweis
            // statt Fehlerseite über den Daten.
            if model.snapshot != nil, let failure = model.loadState.failureMessage {
                HStack(spacing: AppSpacing.m) {
                    InlineNotice(message: failure, tone: .warning)
                    Button("Erneut laden") { Task { await model.load() } }
                }
                .padding(.horizontal, AppSpacing.l)
                .padding(.top, AppSpacing.m)
            }
        }
        .workspaceNavigationTitle(navigationTitle)
        #if os(iOS)
        // Klein und mit Menüpfeil: Der Monat ist Auswahl, nicht Überschrift.
        .environment(\.prefersProminentNavigationTitle, false)
        #endif
        .workspaceToolbar {
            #if os(iOS)
            // Auch nach der ersten Einrichtung führt die Übersicht direkt
            // zu den Datenquellen. Die Monatsauswahl bleibt in der Mitte.
            if showsDashboardContent {
                ToolbarItem(placement: .topBarLeading) {
                    addSourceButton
                }
            }
            if let onShowSettings {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onShowSettings) {
                        Label("Einstellungen", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("dashboard-settings")
                }
            }
            #else
            ToolbarItemGroup {
                if bankSync.syncableConnectionCount > 0 {
                    syncAllBanksButton
                }
                addSourceButton
            }
            #endif
        }
        #if os(iOS)
        .modifier(MonthTitleMenu(
            model: model,
            title: navigationTitle,
            isEnabled: showsDashboardContent,
            indicator: pullIndicator
        ))
        .pullRefreshIndicator(pullIndicator)
        #endif
        .reloadWhenVisible(revision: model.dataRevision) {
            // MacUX-Perf (Apple: <100 ms Main-Thread pro diskreter
            // Interaktion): Revisions-Stürme (Bulk-Aktionen, Import-Folgen)
            // kumulieren in EINEN Load; die Erstladung bleibt sofortig.
            if model.loadState != .idle {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            await model.load()
            await bankSync.refreshAvailability(dependencies: dependencies)
        }
        #if os(macOS)
        // ⌘R lädt die Übersicht neu, ⌘Z/⇧⌘Z nutzen den gemeinsamen Verlauf
        // (auch nach dem Schließen des Detail-Sheets). Kein Suchfeld: ⌘F aus.
        .modifier(SectionFocusedActions(refresh: { await model.load() }, undoService: dependencies.undoService))
        #endif
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .day(let date):
                DayBookingsSheet(date: date, model: model, dependencies: dependencies)
            case .categoryDrilldown(let id, let name, let interval, let currency):
                CategoryDrilldownSheet(
                    categoryID: id,
                    categoryName: name,
                    dateInterval: interval,
                    currency: currency,
                    dependencies: dependencies
                )
            case .addDataSource:
                AddDataSourceView(dependencies: dependencies) {
                    activeSheet = nil
                }
                #if os(macOS)
                .frame(width: 520, height: 620)
                #endif
            case .addTransaction:
                AddTransactionSheet(dependencies: dependencies) {
                    Task { await model.load() }
                }
            case .reviewQueue:
                ReviewQueueView(dependencies: dependencies)
                    #if os(macOS)
                    .frame(width: 720, height: 540)
                    #else
                    .presentationDetents([.large])
                    #endif
            case .transactionDetail(let txnID):
                TransactionDetailSheet(transactionID: txnID, dependencies: dependencies)
                    #if os(macOS)
                    // Kompaktes Read-Detail: kein Detent, unter macOS 26
                    // schrumpfen Detents das Sheet unter die Fix-Größe und
                    // der Inhalt schwebt zentriert.
                    .frame(width: 520, height: 620)
                    #else
                    .presentationDetents([.medium, .large])
                    #endif
            case .importIssues(let batchID, let subtitle, let importModel):
                ImportBatchIssuesSheet(batchID: batchID, subtitle: subtitle, model: importModel)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
            }
        }
    }

    /// iOS: Der Tab heißt bereits „Übersicht“; die Leiste nennt deshalb den
    /// gezeigten Monat, statt den Tab-Namen zu wiederholen.
    private var navigationTitle: String {
        #if os(macOS)
        String(localized: "Übersicht")
        #else
        if showsDashboardContent, let interval = model.dashboardInterval {
            return AppDateFormatter.monthTitle(interval.start)
        }
        return String(localized: "Übersicht")
        #endif
    }

    /// Monatstitel relativ zum laufenden Monat (Monatsauswahl im Titel).
    static func monthTitle(offset: Int, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = calendar.date(byAdding: .month, value: offset, to: now) ?? now
        return AppDateFormatter.monthTitle(date, now: now, calendar: calendar)
    }

    private var firstRunContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                VStack(alignment: .leading, spacing: AppSpacing.m) {
                    Text("Willkommen").eyebrowStyle()
                    Text("Dein Monat beginnt\nmit echten Daten.")
                        .font(AppTypography.heroMetric)
                        .tracking(-1)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Verbinde eine Bank oder importiere eine Datei. Danach siehst du Cashflow, Kategorien und Prognose für den aktuellen Monat.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 560, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: AppSpacing.m) {
                            firstRunActionButtons
                        }
                        VStack(alignment: .leading, spacing: AppSpacing.m) {
                            firstRunActionButtons
                        }
                    }
                    .controlSize(.large)
                    .padding(.top, AppSpacing.m)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 0) {
                        firstRunFeature("01", "Bank verbinden", "Umsätze über Enable Banking abrufen.")
                        Rectangle().fill(AppPalette.hairline).frame(width: 1)
                        firstRunFeature("02", "Datei importieren", "CSV-, Excel- oder PDF-Auszüge deiner Bank lokal einlesen.")
                        Rectangle().fill(AppPalette.hairline).frame(width: 1)
                        #if os(macOS)
                        firstRunFeature("03", "Lokal & privat", "Alle Daten bleiben auf diesem Mac.")
                        #else
                        firstRunFeature("03", "Lokal & privat", "Alle Daten bleiben lokal auf diesem Gerät.")
                        #endif
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 560)

                    VStack(alignment: .leading, spacing: 0) {
                        firstRunFeature("01", "Bank verbinden", "Umsätze über Enable Banking abrufen.")
                        Divider()
                        firstRunFeature("02", "Datei importieren", "CSV-, Excel- oder PDF-Auszüge deiner Bank lokal einlesen.")
                        Divider()
                        #if os(macOS)
                        firstRunFeature("03", "Lokal & privat", "Alle Daten bleiben auf diesem Mac.")
                        #else
                        firstRunFeature("03", "Lokal & privat", "Alle Daten bleiben lokal auf diesem Gerät.")
                        #endif
                    }
                }
                .appSurface(.groupedContent)

            }
            .frame(maxWidth: 820, alignment: .leading)
            #if os(macOS)
            .padding(.horizontal, 48)
            .padding(.vertical, 56)
            #else
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.vertical, AppSpacing.l)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .workspaceCanvas()
    }

    private func firstRunFeature(_ number: String, _ title: LocalizedStringKey, _ message: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: number)
                .font(AppTypography.stepNumber)
                .foregroundStyle(.tertiary)
            Text(title).font(AppTypography.sectionTitle)
            Text(message)
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        #if os(iOS)
        // Ohne Karte bündig mit dem Seitenrand.
        .padding(.vertical, 18)
        #else
        .padding(18)
        #endif
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var firstRunActionButtons: some View {
        Button {
            activeSheet = .addDataSource
        } label: {
            Label("Datenquelle verbinden oder importieren", systemImage: "building.columns")
        }
        .primaryActionStyle()
        .accessibilityHint("Öffnet die Auswahl für Bankverbindung und Dateiimport.")

        Button {
            activeSheet = .addTransaction
        } label: {
            Label("Transaktion manuell erfassen", systemImage: "plus.circle")
        }
        .secondaryActionStyle()
        .accessibilityHint("Erfordert ein vorhandenes Konto.")
    }

    static func reviewQueueLabel(for summary: ReviewSummary) -> String {
        func pluralized(_ count: Int, singular: String, plural: String) -> String {
            count == 1 ? singular : plural
        }
        // Der wichtigste Grund steht im Klartext; weitere offene Prüfungen
        // werden mitgezählt, damit die Zahl zum Sidebar-Badge passt.
        func withRemainder(_ label: String, shown: Int) -> String {
            let remainder = summary.totalCount - shown
            return remainder > 0 ? String(localized: "\(label) · +\(remainder) weitere") : label
        }
        if summary.uncategorizedCount > 0 {
            return withRemainder(
                pluralized(
                    summary.uncategorizedCount,
                    singular: String(localized: "1 Transaktion ohne Kategorie"),
                    plural: String(localized: "\(summary.uncategorizedCount) Transaktionen ohne Kategorie")
                ),
                shown: summary.uncategorizedCount
            )
        }
        if summary.transferCandidateCount > 0 {
            return withRemainder(
                pluralized(
                    summary.transferCandidateCount,
                    singular: String(localized: "1 möglicher Transfer"),
                    plural: String(localized: "\(summary.transferCandidateCount) mögliche Transfers")
                ),
                shown: summary.transferCandidateCount
            )
        }
        if summary.unknownMerchantCount > 0 {
            return withRemainder(
                pluralized(
                    summary.unknownMerchantCount,
                    singular: String(localized: "1 unbekannter Händler"),
                    plural: String(localized: "\(summary.unknownMerchantCount) unbekannte Händler")
                ),
                shown: summary.unknownMerchantCount
            )
        }
        if summary.foreignCurrencyCount > 0 {
            return withRemainder(
                pluralized(
                    summary.foreignCurrencyCount,
                    singular: String(localized: "1 Fremdwährungs-Transaktion"),
                    plural: String(localized: "\(summary.foreignCurrencyCount) Fremdwährungs-Transaktionen")
                ),
                shown: summary.foreignCurrencyCount
            )
        }
        if summary.unconfirmedPendingCount > 0 {
            return pluralized(
                summary.unconfirmedPendingCount,
                singular: String(localized: "1 unbestätigte Vormerkung"),
                plural: String(localized: "\(summary.unconfirmedPendingCount) unbestätigte Vormerkungen")
            )
        }
        return String(localized: "Nichts zu prüfen")
    }

    #if os(macOS)
    private static let showsInlineFXNotice = true
    /// iPhone: Ein problemloser eigener Abruf erscheint als Zeile unter der
    /// großen Zahl (`BankRefreshStatusLine`), nicht als Hinweiskasten.
    private static let showsSuccessfulSyncNotice = true
    #else
    private static let showsInlineFXNotice = false
    private static let showsSuccessfulSyncNotice = false
    #endif

    static func importStatusText(for batch: ImportBatch) -> String {
        let processed = batch.importedCount + batch.updatedCount
        let result = processed == 1
            ? String(localized: "1 Transaktion übernommen")
            : String(localized: "\(processed) Transaktionen übernommen")
        let errors = batch.failedCount > 0 ? String(localized: " · \(batch.failedCount) Fehler") : ""
        return String(localized: "Datenstand \(AppDateFormatter.day(batch.completedAt)) · \(result)\(errors)")
    }

    /// Eine dauerhafte Seitenspalte lohnt sich nur, wenn sie tatsächlich
    /// mehrere unabhängige Arbeitsbereiche bündelt.
    static func shouldUseSideRail(availableWidth: CGFloat, nextStepCount: Int) -> Bool {
        availableWidth >= 980 && nextStepCount >= 2
    }

    @ViewBuilder
    /// Status und Routing der kanonischen Übersicht werden zentral verdrahtet.
    private func dashboardContent<Content: View>(
        _ snapshot: AnalyticsSnapshot,
        @ViewBuilder build: (
            (() -> Void)?,
            @escaping (CategoryTotal) -> Void,
            @escaping () -> Void,
            @escaping (Transaction.ID) -> Void
        ) -> Content
    ) -> some View {
        build(
            onShowAllTransactions,
            openCategoryDrilldown,
            { activeSheet = .reviewQueue },
            { activeSheet = .transactionDetail($0) }
        )
    }

    /// Import-, Kurs- und Planungshinweise ergänzen die kanonische Übersicht.
    @ViewBuilder
    private func sharedStatusHeader(_ snapshot: AnalyticsSnapshot) -> some View {
        let showsFX = snapshot.convertedForeignTransactionCount > 0 || snapshot.excludedForeignTransactionCount > 0
        let syncSummary = visibleBankSyncSummary
        // iPhone: der Umrechnungshinweis steht hinter dem ⇄ an der Hauptzahl.
        let showsFXNotice = Self.showsInlineFXNotice && showsFX
        let hasContent = (model.lastImportBatch?.failedCount ?? 0) > 0 || showsFXNotice
            || model.planningDataWarning != nil || syncSummary != nil
        if hasContent {
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                if let syncSummary {
                    bankSyncNotice(syncSummary)
                }
                #if os(iOS)
                // iPhone: der Kurshinweis steht hinter dem ⇄ an der Hauptzahl.
                if let batch = model.lastImportBatch, batch.failedCount > 0 {
                    importIssueNotice(batch)
                }
                #endif
                if let planningDataWarning = model.planningDataWarning {
                    InlineNotice(message: planningDataWarning, title: String(localized: "Hinweis zur Planung"), tone: .warning)
                }
                #if os(macOS)
                importAndConversionLine(CurrencyConversionNotice(
                    snapshot: snapshot,
                    baseCurrency: model.currency,
                    fxSnapshot: model.fxSnapshot,
                    fxIsLoading: model.fxIsLoading
                ))
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("dashboard-shared-status")
        }
    }

    #if os(macOS)
    /// Importproblem und gewöhnliche Umrechnung teilen sich eine leise Zeile,
    /// wenn beides nebeneinander passt. Fehlende oder veraltete Kurse stehen
    /// immer vollständig darunter.
    @ViewBuilder
    private func importAndConversionLine(_ conversion: CurrencyConversionNotice) -> some View {
        if let batch = model.lastImportBatch, batch.failedCount > 0 {
            let stacked = VStack(alignment: .leading, spacing: AppSpacing.s) {
                importIssueNotice(batch)
                conversion
            }
            if conversion.needsAttention {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 0) {
                        importIssueNotice(batch).fixedSize()
                        Spacer(minLength: AppSpacing.l)
                        conversion.fixedSize()
                    }
                    stacked
                }
            }
        } else {
            conversion
        }
    }
    #endif

    /// Hinweis auf fehlgeschlagene Zeilen mit dem direkten Weg zu ihren
    /// Gründen (statt über Konten → Import → Verlauf).
    private func importIssueNotice(_ batch: ImportBatch) -> some View {
        let title = batch.failedCount == 1
            ? String(localized: "1 Zeile nicht importiert")
            : String(localized: "\(batch.failedCount) Zeilen nicht importiert")
        #if os(iOS)
        return Button { openImportIssues(batch) } label: {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppPalette.warning)
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                PlainLinkLabel(title: String(localized: "Details"))
                    .fixedSize()
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityHint("Zeigt die fehlgeschlagenen Zeilen und ihre Gründe.")
        .accessibilityIdentifier("dashboard-import-issues")
        #else
        return HStack(alignment: .center, spacing: AppSpacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AppPalette.warning)
                .accessibilityHidden(true)
            Text(title)
            Button { openImportIssues(batch) } label: {
                PlainLinkLabel(title: String(localized: "Details"))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Details")
            .accessibilityHint("Zeigt die fehlgeschlagenen Zeilen und ihre Gründe.")
            .accessibilityIdentifier("dashboard-import-issues")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dashboard-import-notice")
        #endif
    }

    private var addSourceButton: some View {
        Button { activeSheet = .addDataSource } label: {
            Label("Daten hinzufügen", systemImage: "plus")
        }
        .accessibilityIdentifier("dashboard-add-data")
        .accessibilityHint("Bank verbinden, Datei importieren oder Konto anlegen")
        .help("Bank verbinden, Datei importieren oder Konto anlegen")
    }

    private func openImportIssues(_ batch: ImportBatch) {
        let importModel = ImportModel(dependencies: dependencies)
        let subtitle = [
            importModel.displayName(forProviderIdentifier: batch.providerIdentifier),
            AppDateFormatter.day(batch.completedAt),
            batch.fileName,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
        activeSheet = .importIssues(batchID: batch.id, subtitle: subtitle, model: importModel)
    }

    private var bankSync: BankSyncCoordinator { dependencies.bankSyncCoordinator }

    /// Die volle Übersicht mit Status-Kopf wird gezeigt (siehe `body`).
    private var showsDashboardContent: Bool {
        DashboardScreen(load: model.loadState, snapshot: model.snapshot, hasAnyTransactions: model.hasAnyTransactions)
            .showsDashboardContent
    }

    /// Ruft alle verbundenen Banken auf einmal ab, unabhängig vom
    /// Mindestabstand des automatischen Abrufs.
    @ViewBuilder
    private var syncAllBanksButton: some View {
        if bankSync.isSyncingAll {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Bankdaten werden abgerufen")
                .accessibilityIdentifier("dashboard-sync-all-progress")
        } else {
            Button {
                Task {
                    await dependencies.cloudSyncCoordinator.syncWithBanks(
                        trigger: .manual,
                        dependencies: dependencies
                    )
                }
            } label: {
                Label("Alle aktualisieren", systemImage: "arrow.clockwise")
            }
            .accessibilityLabel("Alle verbundenen Banken jetzt abrufen")
            .accessibilityIdentifier("dashboard-sync-all")
            .help("Umsätze und Kontostände aller verbundenen Banken jetzt abrufen")
        }
    }

    /// Ein stiller, erfolgreicher Automatik-Abruf braucht keine Meldung:
    /// gezeigt werden Probleme und das Ergebnis eines eigenen Klicks.
    private var visibleBankSyncSummary: BankSyncRunSummary? {
        guard let summary = bankSync.lastSummary,
              summary.hasProblems || (summary.trigger == .manual && Self.showsSuccessfulSyncNotice) else { return nil }
        return summary
    }

    /// Abruf läuft, oder ein eigener Abruf ist eben ohne Probleme fertig.
    private var bankRefreshStatus: BankRefreshStatus? {
        if bankSync.isSyncingAll { return .syncing }
        if let summary = bankSync.lastSummary, summary.trigger == .manual,
           !summary.hasProblems, summary.syncedConnectionCount > 0 {
            return .finished(newCount: summary.importedCount)
        }
        return nil
    }

    private func bankSyncNotice(_ summary: BankSyncRunSummary) -> some View {
        #if os(iOS)
        // iPhone: Text über die volle Breite, ohne Karte (ruhige iPhone-
        // Gestaltung), Aktion darunter. Neben den Knöpfen wurde der Text
        // vorher in eine schmale Spalte gequetscht und sehr hoch.
        let tone: AppTone = summary.hasProblems ? .warning : .positive
        return HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                // Wie die übrigen Hinweise der Übersicht (`highlightRow`).
                Image(systemName: tone.defaultSystemImage)
                    .foregroundStyle(tone.foregroundColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.hasProblems
                         ? String(localized: "Bankabruf unvollständig")
                         : String(localized: "Bankabruf fertig"))
                        .font(.body.weight(.medium))
                    Text(summary.message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                    if summary.hasProblems, let onShowAccounts {
                        // Im Textblock, damit der Link bündig unter dem Text steht.
                        Button("Konten öffnen", action: onShowAccounts)
                            .secondaryActionStyle()
                            .padding(.top, 2)
                            .accessibilityIdentifier("dashboard-sync-open-accounts")
                    }
                }
                Spacer(minLength: 0)
                Button {
                    bankSync.dismissSummary()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 30, height: 30)
                        .padding(7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Meldung zum Bankabruf schließen")
                .accessibilityIdentifier("dashboard-sync-dismiss")
        }
        .accessibilityIdentifier("dashboard-sync-notice")
        #else
        HStack(alignment: .center, spacing: AppSpacing.s) {
            InlineNotice(
                message: summary.message,
                title: summary.hasProblems
                    ? String(localized: "Bankabruf unvollständig")
                    : String(localized: "Bankabruf fertig"),
                tone: summary.hasProblems ? .warning : .positive
            )
            if summary.hasProblems, let onShowAccounts {
                Button("Konten öffnen", action: onShowAccounts)
                    .controlSize(.small)
                    .accessibilityIdentifier("dashboard-sync-open-accounts")
            }
            Button {
                bankSync.dismissSummary()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Meldung zum Bankabruf schließen")
            .accessibilityIdentifier("dashboard-sync-dismiss")
        }
        .accessibilityIdentifier("dashboard-sync-notice")
        #endif
    }

    /// WP12 (§91): Drilldown routet die Kategorie-ID; Namen sind kein
    /// stabiler Identifier (Namenskollisionen → falscher Drilldown).
    private func openCategoryDrilldown(_ item: CategoryTotal) {
        guard let interval = model.dashboardInterval else { return }
        activeSheet = .categoryDrilldown(
            id: item.categoryID,
            name: item.name,
            interval: interval,
            currency: model.currency
        )
    }
}

struct MonthlyCashflowChart: View {
    let points: [MonthlyCashflowPoint]
    var currency: CurrencyCode = .eur
    /// MacUX-Audit: Klick auf einen Balken → Drilldown in die Transaktionen
    /// dieses Monats. Ohne Callback bleibt das Chart rein informativ.
    var onMonthTap: ((DateInterval) -> Void)?
    var showsHeading = true

    /// Hover-Zustand (Produkt-Wunsch 29.08.2026): exakte Einnahmen/Ausgaben/
    /// Netto pro Monat als Tooltip.
    @State private var hoveredPoint: MonthlyCashflowPoint?
    @State private var hoverLocation: CGPoint = .zero

    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            if showsHeading {
            VStack(alignment: .leading, spacing: 2) {
                Text("Cashflow")
                    .font(.title3.weight(.semibold))
            }
            }
            cashflowChart
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cashflowChart: some View {
        let barSpan = CashflowBarLayout.span(monthCount: points.count)
        return Chart {
            ForEach(points) { point in
                BarMark(
                    x: .value("Monat", point.monthStart, unit: .month),
                    y: .value("Betrag", NSDecimalNumber(decimal: point.income).doubleValue),
                    width: .ratio(0.92)
                )
                .position(by: .value("Art", incomeSeries), axis: .horizontal, span: barSpan)
                .cornerRadius(3)
                .foregroundStyle(by: .value("Art", incomeSeries))
                .opacity(hoveredPoint == nil || hoveredPoint?.id == point.id ? 1 : 0.45)

                BarMark(
                    x: .value("Monat", point.monthStart, unit: .month),
                    // Überwiegen Erstattungen, ist der Wert negativ und der
                    // Balken steht unter der gemeinsamen Nulllinie.
                    y: .value("Betrag", NSDecimalNumber(decimal: point.spending).doubleValue),
                    width: .ratio(0.92)
                )
                .position(by: .value("Art", spendingSeries), axis: .horizontal, span: barSpan)
                .cornerRadius(3)
                .foregroundStyle(by: .value("Art", spendingSeries))
                .opacity(hoveredPoint == nil || hoveredPoint?.id == point.id ? 1 : 0.45)
            }
            RuleMark(y: .value("Null", 0))
                .foregroundStyle(Color.primary.opacity(0.18))
                .lineStyle(StrokeStyle(lineWidth: 1))
        }
        .chartYAxis {
            if !privacyState.hidesAmounts {
                AxisMarks(position: .trailing) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                        .foregroundStyle(Color.primary.opacity(0.1))
                    AxisValueLabel()
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .month)) { _ in
                AxisValueLabel(format: .dateTime.month(.abbreviated), centered: true)
                    .foregroundStyle(Color.secondary)
            }
        }
        .chartLegend(position: .top, alignment: .leading, spacing: 12)
        .chartForegroundStyleScale(domain: [incomeSeries, spendingSeries], range: Self.seriesColors)
        .chartAccessibilitySummary(ChartAccessibility.monthlyCashflowSummary(points: points, currency: currency, amountsHidden: privacyState.hidesAmounts))
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let frame = proxy.plotFrame.map { geometry[$0] } ?? CGRect(origin: .zero, size: geometry.size)
                if let hoveredPoint, let band = bandFrame(for: hoveredPoint, proxy: proxy, plotFrame: frame) {
                    Rectangle()
                        .fill(AppPalette.brand.opacity(0.07))
                        .frame(width: band.width)
                        .position(x: band.midX, y: frame.midY)
                        .allowsHitTesting(false)
                }
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            updateHover(at: location, proxy: proxy, plotFrame: frame)
                        case .ended:
                            hoveredPoint = nil
                        }
                    }
                    .onTapGesture { location in
                        guard onMonthTap != nil, !points.isEmpty else { return }
                        let plotX = location.x - frame.minX
                        guard frame.width > 0,
                              (0...frame.width).contains(plotX),
                              let tappedDate: Date = proxy.value(atX: plotX),
                              let point = Self.nearestPoint(to: tappedDate, in: points) else { return }
                        open(point)
                    }
                if let hoveredPoint {
                    tooltip(for: hoveredPoint)
                        .position(
                            x: clamp(
                                hoverLocation.x,
                                min: 90,
                                max: max(90, geometry.size.width - 90)
                            ),
                            y: clamp(
                                hoverLocation.y - 12,
                                min: 46,
                                max: max(46, geometry.size.height - 40)
                            )
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: 210)
        .accessibilityRepresentation {
            VStack {
                ForEach(points) { point in
                    if onMonthTap != nil {
                        Button(accessibilityLabel(for: point)) {
                            open(point)
                        }
                    } else {
                        Text(accessibilityLabel(for: point))
                    }
                }
            }
        }
        .accessibilityHint(onMonthTap == nil ? "" : String(localized: "Balken antippen, um die Transaktionen des Monats zu öffnen."))
    }

    /// Einnahmen grün, Ausgaben rot: auf einen Blick lesbar. Die Töne der
    /// Palette sind auf dem iPhone etwas weicher als auf dem Mac.
    private static var seriesColors: [Color] { [AppPalette.chartIncome, AppPalette.chartExpense] }

    /// Serien-/Legendenbeschriftungen; Domain der Farbskala und Werte der
    /// Marks müssen identisch sein.
    private var incomeSeries: String { String(localized: "Einnahmen") }
    private var spendingSeries: String { String(localized: "Ausgaben") }

    // MARK: - Hover

    private func updateHover(at location: CGPoint, proxy: ChartProxy, plotFrame: CGRect) {
        let plotX = location.x - plotFrame.minX
        guard plotFrame.width > 0, (0...plotFrame.width).contains(plotX),
              let tappedDate: Date = proxy.value(atX: plotX),
              let point = Self.nearestPoint(to: tappedDate, in: points) else {
            hoveredPoint = nil
            return
        }
        hoverLocation = location
        hoveredPoint = point
    }

    /// Spaltenband für den gehoverten Monat (x-Positionen von Monatsstart
    /// bis Folgemonat), dient der visuellen Hover-Hervorhebung.
    private func bandFrame(
        for point: MonthlyCashflowPoint,
        proxy: ChartProxy,
        plotFrame: CGRect
    ) -> CGRect? {
        guard let startX = proxy.position(forX: point.monthStart) else { return nil }
        guard let nextMonth = Calendar.current.date(byAdding: .month, value: 1, to: point.monthStart),
              let endX = proxy.position(forX: nextMonth) else {
            return CGRect(x: startX - 10, y: 0, width: 20, height: plotFrame.height)
        }
        let width = max(12, abs(endX - startX))
        return CGRect(x: startX, y: 0, width: width, height: plotFrame.height)
    }

    private func tooltip(for point: MonthlyCashflowPoint) -> some View {
        let net = point.income - point.spending
        return ChartHoverTooltip(
            title: AppDateFormatter.monthYear(point.monthStart),
            rows: [
                ChartHoverTooltip.Row(label: incomeSeries, value: amount(point.income), color: AppPalette.chartIncome),
                ChartHoverTooltip.Row(label: spendingSeries, value: amount(point.spending), color: AppPalette.chartExpense),
                ChartHoverTooltip.Row(label: String(localized: "Netto"), value: amount(net), color: nil)
            ]
        )
    }

    private func amount(_ value: Decimal) -> String {
        PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState)
    }

    /// Der Monat, in dem das Datum liegt, sonst der nächste Datenpunkt.
    /// Der Ausgabenbalken steht in der zweiten Monatshälfte; der nächste
    /// Monatsanfang wäre dort schon der des Folgemonats.
    /// `nonisolated`: Mapping-Logik ohne UI-Bezug, von überall aufrufbar.
    nonisolated static func nearestPoint(
        to date: Date,
        in points: [MonthlyCashflowPoint],
        calendar: Calendar = .current
    ) -> MonthlyCashflowPoint? {
        points.first { calendar.isDate($0.monthStart, equalTo: date, toGranularity: .month) } ?? points.min {
            abs($0.monthStart.timeIntervalSince(date)) < abs($1.monthStart.timeIntervalSince(date))
        }
    }

    private func open(_ point: MonthlyCashflowPoint) {
        guard let interval = Self.monthInterval(containing: point.monthStart) else { return }
        onMonthTap?(interval)
    }

    private func accessibilityLabel(for point: MonthlyCashflowPoint) -> String {
        let income = PrivacyAwareMoney.accessibilityLabel(point.income, currency: currency, privacy: privacyState)
        let spending = PrivacyAwareMoney.accessibilityLabel(point.spending, currency: currency, privacy: privacyState)
        return String(localized: "\(AppDateFormatter.monthYear(point.monthStart)): Einnahmen \(income), Ausgaben \(spending)")
    }

    nonisolated static func monthInterval(containing date: Date, calendar: Calendar = .current) -> DateInterval? {
        guard let start = calendar.date(from: calendar.dateComponents([.year, .month], from: date)),
              let end = calendar.date(byAdding: .month, value: 1, to: start) else { return nil }
        return DateInterval(start: start, end: end)
    }

    private func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, lower), upper)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        DashboardView(dependencies: PreviewDependencies.dependencies())
    }
}
#endif

#if os(iOS)
/// Monatsauswahl im Titel der iPhone-Übersicht. Ohne Daten gibt es nichts
/// auszuwählen; dann entfallen Menü und Pfeil neben dem Titel. Eigener
/// Titel statt `toolbarTitleMenu`, damit er beim Ziehen zum Abrufen dem
/// Tropfen weichen kann (`PullRefreshTitle`).
private struct MonthTitleMenu: ViewModifier {
    let model: DashboardModel
    let title: String
    let isEnabled: Bool
    let indicator: PullRefreshIndicator

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .principal) {
                PullRefreshTitle(indicator: indicator) {
                    if isEnabled {
                        Menu {
                            ForEach(0..<12, id: \.self) { back in
                                Button {
                                    Task { await model.showMonth(offset: -back) }
                                } label: {
                                    if model.monthOffset == -back {
                                        Label(DashboardView.monthTitle(offset: -back), systemImage: "checkmark")
                                    } else {
                                        Text(DashboardView.monthTitle(offset: -back))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(title)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                    .background(.quaternary, in: Circle())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(title))
                        .accessibilityHint(Text("Monat wählen"))
                        .accessibilityIdentifier("dashboard-month-menu")
                    } else {
                        Text(title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
    }
}
#endif

/// Was die Übersicht zeigt (AGENTS #37): `ScreenState` mit der Übersicht
/// als Inhalt; ohne eine einzige Buchung ist der geladene Inhalt der
/// Erststart. Vorhandene Zahlen bleiben beim Nachladen und nach einem
/// fehlgeschlagenen Nachladen stehen (Hinweis statt Fehlerseite).
enum DashboardScreen: Equatable {
    case loading
    case failed(String)
    case empty
    case firstRun
    case dashboard(AnalyticsSnapshot)

    init(load: LoadState, snapshot: AnalyticsSnapshot?, hasAnyTransactions: Bool) {
        switch ScreenState(load: load, hasContent: snapshot != nil) {
        case .loading: self = .loading
        case .failed(let message): self = .failed(message)
        case .empty: self = hasAnyTransactions ? .empty : .firstRun
        case .content:
            if let snapshot, hasAnyTransactions {
                self = .dashboard(snapshot)
            } else {
                self = .firstRun
            }
        }
    }

    /// Die volle Übersicht mit Status-Kopf wird gezeigt.
    var showsDashboardContent: Bool {
        if case .dashboard = self { return true }
        return false
    }
}
