import SwiftUI

struct FixkostenView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasUndoService & HasUserDefaults

    private let dependencies: Dependencies
    @Environment(\.isWorkspaceActive) private var isWorkspaceActive
    @State private var model: FixkostenModel
    @State private var commitmentPendingDeletion: RecurringCommitment?
    /// iOS: geöffnetes Zahlungsplan-Detail im Navigationsstapel.
    @State private var pushedCommitmentID: UUID?
    @State private var activeSheet: FixkostenSheet?
    private enum Workspace: String, CaseIterable, Identifiable {
        case upcoming = "Anstehend", all = "Zahlungspläne", suggestions = "Vorschläge"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .upcoming: String(localized: "Anstehend")
            case .all: String(localized: "Zahlungspläne")
            case .suggestions: String(localized: "Vorschläge")
            }
        }
    }
    @State private var workspace: Workspace = .upcoming
    @State private var filter: FixkostenOverviewFilter = .all
    @State private var searchText = ""
    @State private var selectedCommitmentID: RecurringCommitment.ID?
    @State private var showsInspector = false
    @State private var sortOrder = [KeyPathComparator(\FixkostenOverviewRow.name)]
    @State private var showsHiddenSuggestions = false
    /// iOS: Stapel zum Prüfen erkannter Wiederkehrender.
    @State private var showsSuggestionReview = false
    @Environment(PrivacyPresentationState.self) private var privacyState

    private enum FixkostenSheet: Identifiable {
        case create
        case edit(RecurringCommitment)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let commitment): "edit-\(commitment.id.uuidString)"
            }
        }
    }

    /// iOS: Eintrag, dessen Detail nach dem ersten Laden geöffnet wird
    /// (Sprung aus dem Plan-Tab).
    @State private var pendingOpenCommitmentID: UUID?

    init(dependencies: Dependencies, openCommitmentID: UUID? = nil) {
        self.dependencies = dependencies
        _model = State(initialValue: FixkostenModel(dependencies: dependencies))
        _pendingOpenCommitmentID = State(initialValue: openCommitmentID)
    }

    var body: some View {
        Group {
            switch ScreenState(
                load: model.loadState,
                hasContent: !(model.commitments.isEmpty && model.suggestions.isEmpty && model.hiddenSuggestions.isEmpty)
            ) {
            case .loading:
                LoadingStateView()
            case .failed(let errorMessage):
                ErrorStateView(message: errorMessage) {
                    Task { await model.load() }
                }
            case .empty:
                emptyList
            case .content:
                #if os(macOS)
                macWorkspace
                #else
                mobileList
                #endif
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: AppSpacing.s) {
                if !model.commitments.isEmpty, let errorMessage = model.loadState.failureMessage {
                    HStack(spacing: AppSpacing.m) {
                        InlineNotice(message: errorMessage, title: String(localized: "Zahlungspläne konnten nicht neu geladen werden"), tone: .critical)
                        Button("Erneut versuchen") { Task { await model.load() } }
                    }
                }
                if let actionError = model.actionError {
                    InlineNotice(message: actionError, tone: .critical, onDismiss: { model.dismissActionError() })
                }
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.bottom, AppSpacing.s)
        }
        .accessibilityIdentifier("screen-ready-recurring")
        .workspaceNavigationTitle(String(localized: "Wiederkehrend"))
        .workspaceHeading(
            String(localized: "Wiederkehrend"),
            subtitle: String(localized: "Fixkosten, Abos und geplante Einnahmen"),
            eyebrow: String(localized: "Planung")
        )
        .workspaceCanvas()
        .reloadWhenVisible(revision: model.dataRevision) { await model.load() }
        #if os(macOS)
        // ⌘R lädt neu. ⌘Z widerruft zuerst den eigenen Vorschlagsschritt,
        // sonst den gemeinsamen Verlauf (`TransactionUndoActions.resolved`).
        .modifier(SectionFocusedActions(refresh: { await model.load() }, undoService: dependencies.undoService, sectionUndo: TransactionUndoActions(suggestionUndoOf: model)))
        #endif
        .workspaceToolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    activeSheet = .create
                } label: {
                    Label("Neuer Eintrag", systemImage: "plus")
                }
                .accessibilityLabel("Zahlungsplan oder wiederkehrende Einnahme erfassen")
                .help("Neuen Zahlungsplan anlegen")
            }
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsInspector.toggle()
                } label: {
                    Label(
                        showsInspector ? String(localized: "Details ausblenden") : String(localized: "Details einblenden"),
                        systemImage: "sidebar.right"
                    )
                }
                .help(showsInspector ? String(localized: "Details ausblenden") : String(localized: "Details einblenden"))
            }
            #endif
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .create:
                FixkostenCreateSheet(dependencies: dependencies) {
                    Task { await model.load() }
                }
            case .edit(let commitment):
                FixkostenDetailSheet(
                    commitment: commitment,
                    nextDueDate: model.nextExpectedDates[commitment.id],
                    dependencies: dependencies,
                    onChanged: { Task { await model.load() } }
                )
            }
        }
        .deletionDialog(
            Self.deletionTitle,
            message: Self.deletionMessage,
            pending: $commitmentPendingDeletion,
            isActive: pushedCommitmentID == nil,
            onDelete: delete
        )
        .onChange(of: model.commitments) { _, commitments in
            guard let selectedCommitmentID,
                  !commitments.contains(where: { $0.id == selectedCommitmentID }) else { return }
            self.selectedCommitmentID = nil
        }
        .onDisappear {
            // Der innere Inspector wird vor dem Wechsel des äußeren
            // NavigationSplitView-Tabs geschlossen. So bleibt die Sidebar
            // stabil und wird nicht auf Minimalbreite zusammengedrückt.
            showsInspector = false
            selectedCommitmentID = nil
        }
    }

    private static let deletionTitle: LocalizedStringKey = "Zahlungsplan löschen?"
    private static let deletionMessage: LocalizedStringKey = "Die Zuordnungen zu Transaktionen werden ebenfalls entfernt."

    private func delete(_ commitment: RecurringCommitment) {
        if selectedCommitmentID == commitment.id { selectedCommitmentID = nil }
        if pushedCommitmentID == commitment.id { pushedCommitmentID = nil }
        Task { await model.delete(commitment) }
    }

    private var rows: [FixkostenOverviewRow] {
        model.commitments.map { commitment in
            FixkostenOverviewRow(
                commitment: commitment,
                resolution: model.currentPeriodResolutions[commitment.id],
                nextDate: model.nextExpectedDates[commitment.id] ?? commitment.nextExpectedDate
            )
        }
    }

    private var visibleRows: [FixkostenOverviewRow] {
        FixkostenPresentation.filtered(rows, filter: filter, searchText: searchText)
            .sorted(using: sortOrder)
    }

    private var selectedRow: FixkostenOverviewRow? {
        guard let selectedCommitmentID else { return nil }
        return rows.first { $0.id == selectedCommitmentID }
    }

    #if os(macOS)
    private var macWorkspace: some View {
        DetailPaneLayout(
            isPresented: isWorkspaceActive && showsInspector,
            paneWidth: 320,
            paneAccessibilityLabel: String(localized: "Zahlungsplandetails")
        ) {
            macWorkspaceContent
        } pane: {
            commitmentInspectorContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("screen-ready-recurring")
    }

    private var macWorkspaceContent: some View {
        VStack(spacing: AppSpacing.m) {
            summaryBar
            workspacePicker
            switch workspace {
            case .upcoming:
                ScrollView {
                    if model.upcomingWithin30Days.isEmpty {
                        EmptyStateView(
                            title: String(localized: "Keine offenen Termine"),
                            message: String(localized: "In den nächsten 30 Tagen ist nichts fällig. Alle Einträge findest du unter Zahlungspläne."),
                            systemImage: "calendar.badge.checkmark"
                        )
                        .frame(height: 280)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(model.upcomingWithin30Days.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 { Divider().padding(.leading, 60) }
                                upcomingPaymentButton(entry)
                            }
                        }
                        .financeCard(padding: AppSpacing.s)
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.bottom, AppSpacing.xl)
                    }
                }
            case .all:
                filterBar
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                commitmentsTable
                    .tableCard()
            case .suggestions:
                ScrollView {
                    // Fester Stapel: Ohne ihn legten sich Leerzustand und
                    // ausgeblendete Vorschläge übereinander.
                    VStack(alignment: .leading, spacing: AppSpacing.l) {
                        if !model.suggestions.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { index, series in
                                    if index > 0 { Divider() }
                                    suggestionRow(series)
                                }
                            }
                            .financeCard(padding: AppSpacing.s)
                        } else if model.hiddenSuggestions.isEmpty {
                            EmptyStateView(
                                title: String(localized: "Keine Vorschläge"),
                                message: String(localized: "Neue wiederkehrende Muster erscheinen hier zur Bestätigung."),
                                systemImage: "sparkles"
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 280)
                        } else {
                            // Nur ausgeblendete: leise Zeile statt großem
                            // Leerzustand, damit die Liste darunter lesbar bleibt.
                            Label("Keine neuen Vorschläge. Neue wiederkehrende Muster erscheinen hier zur Bestätigung.", systemImage: "sparkles")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        hiddenSuggestionsSection
                    }
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                    .padding(.bottom, AppSpacing.xl)
                }
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("screen-ready-recurring")

    }

    @ViewBuilder
    private var commitmentInspectorContent: some View {
        if let row = selectedRow {
            commitmentInspector(row)
                .id(row.id)
        } else {
            ContentUnavailableView(
                "Kein Eintrag ausgewählt",
                systemImage: "sidebar.right",
                description: Text("Wähle eine Zeile aus, um Details zu sehen.")
            )
        }
    }

    private var commitmentsTable: some View {
        Table(visibleRows, selection: $selectedCommitmentID, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { row in
                nameCell(row)
                    .accessibilityIdentifier("commitment-row-\(row.name)")
                    .contextMenu {
                        Button("Bearbeiten") { activeSheet = .edit(row.commitment) }
                        Button("Löschen", role: .destructive) {
                            commitmentPendingDeletion = row.commitment
                        }
                    }
            }
            .width(min: 120, ideal: 200)
            TableColumn("Nächster Termin", value: \.dateSortValue) { row in
                Text(row.nextDate.map { AppDateFormatter.weekdayDay($0) } ?? String(localized: "Nicht geplant"))
                    .foregroundStyle(row.nextDate == nil ? .secondary : .primary)
            }
            .width(min: 90, ideal: 120, max: 160)
            TableColumn("Betrag", value: \.signedAmount) { row in
                amountCell(row)
            }
            .width(min: 100, ideal: 120, max: 160)
            TableColumn("Turnus", value: \.cadenceSortValue) { row in
                Text(row.commitment.cadence.displayName)
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90, max: 130)
            TableColumn("Richtung", value: \.directionSortValue) { row in
                Text(row.commitment.direction.displayName)
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90, max: 130)
            TableColumn("Status", value: \.statusSortValue) { row in
                statusBadge(row)
            }
            .width(min: 90, ideal: 110)
        }
        .onChange(of: selectedCommitmentID) { _, selection in
            if selection != nil {
                showsInspector = true
            }
        }
        .onDeleteCommand {
            guard let row = selectedRow else { return }
            commitmentPendingDeletion = row.commitment
        }
        .accessibilityLabel("Tabelle der Fixkosten und wiederkehrenden Einnahmen")
    }

    private func nameCell(_ row: FixkostenOverviewRow) -> some View {
        HStack(spacing: AppSpacing.s) {
            IconTile(
                systemName: row.direction == .income ? "arrow.down.left" : "arrow.up.right",
                color: row.direction == .income ? AppPalette.positive : AppPalette.critical,
                size: 24
            )
            Text(row.name)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Zahlungsplan \(row.name)")
    }

    private func amountCell(_ row: FixkostenOverviewRow) -> some View {
        Text(PrivacyAwareMoney.decimalString(row.signedAmount, currency: row.currency, privacy: privacyState))
            .monospacedDigit()
            .foregroundStyle(row.direction == .income ? AppPalette.positive : Color.primary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(
                PrivacyAwareMoney.accessibilityLabel(row.signedAmount, currency: row.currency, privacy: privacyState)
            )
    }

    private func statusBadge(_ row: FixkostenOverviewRow) -> some View {
        StatusBadge(
            title: row.statusTitle,
            tone: row.status.tone,
            systemImage: row.status.systemImage
        )
    }

    #endif

    /// Detail eines Zahlungsplans: Inspector auf dem Mac, Folgeseite auf iOS.
    private func commitmentInspector(_ row: FixkostenOverviewRow) -> some View {
        Form {
            #if os(iOS)
            Section {
                PlainDetailHero(
                    label: "\(row.name) · \(row.commitment.cadence.displayName)",
                    amount: PrivacyAwareMoney.decimalString(row.signedAmount, currency: row.currency, privacy: privacyState),
                    amountTint: row.direction == .income && !privacyState.hidesAmounts ? AppPalette.positive : .primary,
                    status: row.statusTitle,
                    statusSystemImage: row.status.systemImage,
                    // Ruhig: Nur Abweichungen tragen Farbe, „bezahlt“ nicht.
                    statusTint: row.status == .paid ? .secondary : row.status.color
                )
                .listRowSeparator(.hidden)
            }
            #else
            Section {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Label(
                        row.name,
                        systemImage: row.direction == .income ? "arrow.down.circle.fill" : "arrow.up.circle.fill"
                    )
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(row.direction == .income ? AppPalette.positive : .primary)
                    Text(PrivacyAwareMoney.decimalString(row.signedAmount, currency: row.currency, privacy: privacyState))
                        .font(.title2.monospacedDigit())
                    Label(row.statusTitle, systemImage: row.status.systemImage)
                        .foregroundStyle(row.status.color)
                }
                .padding(.vertical, AppSpacing.xs)
            }
            #endif
            Section("Planung") {
                LabeledContent("Nächster Termin", value: row.nextDate.map { AppDateFormatter.weekdayDay($0) } ?? String(localized: "Nicht geplant"))
                if row.nextDate == nil && row.commitment.status == .active {
                    Text("Ohne nächsten Termin erscheint diese Zahlung nicht in der Vorschau.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Termin festlegen") { activeSheet = .edit(row.commitment) }
                        .accessibilityIdentifier("recurring-set-date")
                }
                if let latest = model.latestOccurrenceDates[row.commitment.id] {
                    LabeledContent(
                        row.direction == .income ? String(localized: "Letzter Eingang") : String(localized: "Letzte Zahlung"),
                        value: AppDateFormatter.weekdayDay(latest)
                    )
                }
                LabeledContent("Turnus", value: row.commitment.cadence.displayName)
                LabeledContent("Richtung", value: row.commitment.direction.displayName)
                LabeledContent("Betragsart", value: row.commitment.amountPolicy.displayName)
                LabeledContent("Kategorie") {
                    if let category = model.category(for: row.commitment) {
                        #if os(iOS)
                        HStack(spacing: AppSpacing.s) {
                            CategoryDot(category: category)
                            Text(category.name)
                        }
                        #else
                        Label(category.name, systemImage: category.systemIconName)
                            .foregroundStyle(category.colorToken.color)
                        #endif
                    } else {
                        Text(Category.uncategorizedDisplayName).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                #if os(macOS)
                Button("Bearbeiten") {
                    activeSheet = .edit(row.commitment)
                }
                .keyboardShortcut(.return, modifiers: [.command])
                #endif
                Button(role: .destructive) {
                    commitmentPendingDeletion = row.commitment
                } label: {
                    Text("Löschen").foregroundStyle(AppPalette.critical)
                }
            }
            #if os(iOS)
            .listSectionSeparator(.hidden)
            #endif
        }
        .financeFormStyle()
        .accessibilityLabel("Details zu \(row.name)")
        .accessibilityIdentifier("recurring-inspector-\(row.name)")
        #if os(iOS)
        // iPhone: Folgeseite wie alle Details, „Bearbeiten“ oben rechts.
        .navigationTitle(row.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Bearbeiten") { activeSheet = .edit(row.commitment) }
                    .accessibilityLabel("\(row.name) bearbeiten")
            }
        }
        #endif
    }

    #if os(iOS)
    /// iPhone: Ist der Monat durch? Darunter eine Zeitleiste statt Hero,
    /// „Als Nächstes“, Suche und Filter. Vorschläge als eine Zeile, die den
    /// Prüf-Stapel öffnet.
    private var mobileList: some View {
        List {
            Section {
                if !model.commitments.isEmpty {
                    RecurringHeadline(model: model)
                        .padding(.bottom, AppSpacing.s)
                        .plainListRow()
                }
            }
            // Immer da, auch ohne neue: Man soll sehen, wo Erkanntes landet.
            Section {
                Button {
                    showsSuggestionReview = true
                } label: {
                    PlainLinkLabel(title: suggestionRowTitle)
                        .padding(.vertical, AppSpacing.s)
                }
                .buttonStyle(.plain)
                .plainListRow()
                .accessibilityIdentifier("recurring-suggestions-review")
            }
            ForEach(FixkostenPresentation.mobileGroups(rows: rows, upcoming: model.upcomingWithin30Days), id: \.group) { group, items in
                Section {
                    if group == .thisWeek || group == .later {
                        let sections = FixkostenPresentation.daySections(for: items)
                        ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                            Text(section.title())
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, index == 0 ? AppSpacing.xs : AppSpacing.m)
                                .padding(.bottom, 2)
                                .accessibilityAddTraits(.isHeader)
                                .plainListRow()
                            ForEach(section.items) { item in
                                mobileCommitmentRowButton(item, group: group, showsDate: false)
                            }
                        }
                    } else {
                        ForEach(items) { item in
                            mobileCommitmentRowButton(item, group: group, showsDate: true)
                        }
                    }
                } header: {
                    PlainSectionHeader(group.title)
                        .foregroundStyle(.primary)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(.compact)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(AppPalette.plainCanvas)
        .syncRefreshable { await model.load() }
        // Bestätigter Vorschlag wird zum Zahlungsplan: kurz spürbar.
        .sensoryFeedback(.success, trigger: model.commitments.count) { old, new in new > old }
        .sheet(isPresented: $showsSuggestionReview) {
            RecurringSuggestionReviewSheet(model: model)
        }
        .onChange(of: model.commitments.map(\.id), initial: true) { _, ids in
            guard let id = pendingOpenCommitmentID, ids.contains(id) else { return }
            pendingOpenCommitmentID = nil
            pushedCommitmentID = id
        }
        .navigationDestination(item: $pushedCommitmentID) { id in
            // Aus den aktuellen Zeilen, damit das Detail nach dem Bearbeiten
            // die neuen Werte zeigt.
            if let row = rows.first(where: { $0.id == id }) {
                commitmentInspector(row)
                    .deletionDialog(
                        Self.deletionTitle,
                        message: Self.deletionMessage,
                        pending: $commitmentPendingDeletion,
                        onDelete: delete
                    )
            }
        }
    }

    private func mobileCommitmentRowButton(
        _ item: FixkostenPresentation.MobileItem,
        group: FixkostenPresentation.MobileGroup,
        showsDate: Bool
    ) -> some View {
        Button {
            pushedCommitmentID = item.row.id
        } label: {
            RecurringPlanRow(
                item: item,
                group: group,
                category: model.category(for: item.row.commitment),
                showsDate: showsDate
            )
        }
        .buttonStyle(.plain)
        .plainListRow()
        .accessibilityIdentifier("commitment-row-\(item.row.name)")
        .swipeActions(edge: .trailing) {
            Button("Löschen", role: .destructive) {
                commitmentPendingDeletion = item.row.commitment
            }
        }
    }

    private var suggestionRowTitle: String {
        switch model.suggestions.count {
        case 0: model.hiddenSuggestions.isEmpty
            ? String(localized: "Vorschläge")
            : String(localized: "Ignorierte Vorschläge")
        case 1: String(localized: "1 Vorschlag prüfen")
        default: String(localized: "\(model.suggestions.count) Vorschläge prüfen")
        }
    }
    #endif

    private var emptyList: some View {
        EmptyStateView(
            title: String(localized: "Noch keine Zahlungspläne"),
            message: String(localized: "Erfasse wiederkehrende Beträge wie Miete, Abos oder Gehalt. Regelmäßige Ausgaben erkennt die App auch selbst und schlägt sie hier vor."),
            systemImage: "calendar.badge.plus"
        ) {
            Button("Ersten Eintrag hinzufügen") { activeSheet = .create }
                .primaryActionStyle()
        }
    }

    private var summaryBar: some View {
        PlanningSummaryHero(
            title: String(localized: "Pro Monat"),
            value: formattedSummaryAmount(model.monthlyTotal),
            caption: String(localized: "wiederkehrende Ausgaben im Monatsdurchschnitt"),
            systemImage: "calendar.badge.clock",
            metrics: recurringSummaryMetrics,
            notice: recurringCurrencyNotice
        )
        #if os(macOS)
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        #endif
        .accessibilityLabel("Monatlicher Überblick")
    }

    /// Zwei Kennzahlen, die den Hauptwert ergänzen statt wiederholen:
    /// „Diese Periode" entsprach meist dem Monatswert, „Ø Einnahmen" gehört
    /// nicht in einen Fixkosten-Kopf.
    private var recurringSummaryMetrics: [PlanningSummaryMetric] {
        [
            PlanningSummaryMetric(
                label: String(localized: "Noch offen"),
                value: formattedSummaryAmount(model.openTotal),
                valueColor: model.openTotal > 0 ? AppPalette.warning : .secondary
            ),
            PlanningSummaryMetric(
                label: String(localized: "Nächster Termin"),
                value: (model.upcomingWithin30Days.first { !$0.isOverdue }).map { AppDateFormatter.weekdayDay($0.scheduledDate) } ?? "–"
            )
        ]
    }

    private var upcomingPayments: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Als Nächstes")
                    .font(.headline)
                Spacer()
                Text("kommende 30 Tage")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(model.upcomingWithin30Days.prefix(3).enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Divider()
                                .frame(height: 42)
                                .padding(.horizontal, AppSpacing.m)
                        }
                        upcomingPaymentButton(entry)
                    }
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    ForEach(model.upcomingWithin30Days.prefix(3)) { entry in
                        upcomingPaymentButton(entry)
                    }
                }
            }
        }
        .padding(.horizontal, AppSpacing.l)
        .padding(.vertical, AppSpacing.m)
        .accessibilityElement(children: .contain)
    }

    private func upcomingPaymentButton(_ entry: FixkostenModel.UpcomingEntry) -> some View {
        Button {
            openUpcoming(entry)
        } label: {
            HStack(spacing: AppSpacing.m) {
                DateBadge(date: entry.scheduledDate)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.commitment.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                    Text(upcomingSubtitle(entry))
                        .font(.caption)
                        .foregroundStyle(entry.isOverdue ? AnyShapeStyle(AppPalette.warning) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                }
                .layoutPriority(1)
                Spacer(minLength: AppSpacing.s)
                Text(PrivacyAwareMoney.signedTotal(
                    entry.commitment.expectedAmount,
                    kind: entry.commitment.direction == .expense ? .expense : .income,
                    currency: entry.commitment.currency, privacy: privacyState
                ))
                .font(AppTypography.amount.monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(entry.commitment.direction == .income ? AppPalette.positive : Color.primary)
                #if os(macOS)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                #endif
            }
            .padding(.vertical, 8)
            #if os(macOS)
            .padding(.horizontal, 8)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowHighlightButtonStyle())
        .accessibilityLabel(upcomingAccessibilityLabel(entry))
    }

    private func upcomingDirectionText(_ entry: FixkostenModel.UpcomingEntry) -> String {
        entry.commitment.direction == .income ? String(localized: "Einnahme") : String(localized: "Ausgabe")
    }

    private func upcomingSubtitle(_ entry: FixkostenModel.UpcomingEntry) -> String {
        let date = AppDateFormatter.weekdayDay(entry.scheduledDate)
        let cadence = entry.commitment.cadence.displayName
        let direction = upcomingDirectionText(entry)
        if entry.isOverdue {
            return String(localized: "Überfällig seit \(date) · \(cadence) · \(direction)")
        }
        #if os(iOS)
        // Vorzeichen und Farbe des Betrags zeigen die Richtung bereits.
        return "\(date) · \(cadence)"
        #else
        return "\(date) · \(cadence) · \(direction)"
        #endif
    }

    private func upcomingAccessibilityLabel(_ entry: FixkostenModel.UpcomingEntry) -> String {
        let name = entry.commitment.name
        let direction = upcomingDirectionText(entry)
        let date = AppDateFormatter.weekdayDay(entry.scheduledDate)
        let amount = PrivacyAwareMoney.accessibilityLabel(
            entry.commitment.expectedAmount,
            currency: entry.commitment.currency,
            privacy: privacyState
        )
        return entry.isOverdue
            ? String(localized: "\(name), \(direction), überfällig seit \(date), \(amount)")
            : String(localized: "\(name), \(direction), fällig \(date), \(amount)")
    }

    private func openUpcoming(_ entry: FixkostenModel.UpcomingEntry) {
        #if os(macOS)
        selectedCommitmentID = entry.commitment.id
        showsInspector = true
        #else
        pushedCommitmentID = entry.commitment.id
        #endif
    }

    private var filterBar: some View {
        FilterBar(searchText: $searchText, searchPrompt: String(localized: "Einträge suchen")) {
            Picker(selection: $filter) {
                ForEach(FixkostenOverviewFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            } label: {
                Label("Status: \(filter.title)", systemImage: "line.3.horizontal.decrease")
            }
            #if os(macOS)
            .pickerStyle(.segmented)
            .labelsHidden()
            #else
            .pickerStyle(.menu)
            #endif
            .accessibilityLabel("Zahlungspläne filtern")
        }
    }

    private var workspacePicker: some View {
        Picker("Ansicht", selection: $workspace) {
            ForEach(Workspace.allCases) { item in
                // Offene Vorschläge sichtbar machen, ohne den Reiter zu öffnen.
                if item == .suggestions, !model.suggestions.isEmpty {
                    Text("Vorschläge (\(model.suggestions.count))").tag(item)
                } else {
                    Text(item.title).tag(item)
                }
            }
        }
        .pickerStyle(.segmented)
            .labelsHidden()
        .frame(maxWidth: 420, alignment: .leading)
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("recurring-workspace")
    }

    @ViewBuilder
    private var suggestionBanner: some View {
        if let series = model.suggestions.first { suggestionRow(series) }
    }

    /// Ausgeblendete Vorschläge bleiben erreichbar: Wer „Nicht anzeigen“
    /// versehentlich geklickt hat, holt sie hier zurück.
    @ViewBuilder
    private var hiddenSuggestionsSection: some View {
        if !model.hiddenSuggestions.isEmpty {
            DisclosureGroup(isExpanded: $showsHiddenSuggestions) {
                VStack(spacing: 0) {
                    ForEach(Array(model.hiddenSuggestions.enumerated()), id: \.element.id) { index, series in
                        if index > 0 { Divider() }
                        HStack(spacing: AppSpacing.s) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(series.displayName)
                                    .lineLimit(1)
                                Text("\(FixkostenPresentation.suggestionSubtitle(cadence: series.cadence.displayName, occurrenceCount: series.occurrences.count)) · \(model.accountLabel(for: series))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            MoneyText(money: Money(amount: series.medianAmount, currency: series.currency))
                                .foregroundStyle(.secondary)
                            Button("Wieder anzeigen") {
                                Task { await model.restoreSuggestion(series) }
                            }
                            .secondaryActionStyle()
                            .controlSize(.small)
                            .accessibilityLabel("Vorschlag für \(series.displayName) wieder anzeigen")
                        }
                        .padding(.horizontal, AppSpacing.m)
                        .padding(.vertical, AppSpacing.s)
                    }
                }
                .financeCard(padding: AppSpacing.s)
                .padding(.top, AppSpacing.s)
            } label: {
                // Die ganze Zeile klappt auf, nicht nur das kleine Dreieck.
                Text("Ausgeblendete Vorschläge (\(model.hiddenSuggestions.count))")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation { showsHiddenSuggestions.toggle() }
                    }
                    // Nur die Kopfzeile benennen: am ganzen Bereich würde die
                    // Beschriftung auch die Knöpfe darin überschreiben.
                    .accessibilityIdentifier("recurring-hidden-suggestions")
            }
        }
    }

    private func suggestionRow(_ series: RecurringSeries) -> some View {
        #if os(macOS)
        HStack(spacing: AppSpacing.s) {
            IconTile(systemName: "sparkles", color: AppPalette.brand, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(series.displayName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(FixkostenPresentation.suggestionSubtitle(cadence: series.cadence.displayName, occurrenceCount: series.occurrences.count)) · \(model.accountLabel(for: series))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            MoneyText(money: Money(amount: series.medianAmount, currency: series.currency))
            Button("Bestätigen") {
                Task { await model.confirmSuggestion(series, categoryID: series.categoryID) }
            }
            .secondaryActionStyle()
            .controlSize(.small)
            .accessibilityLabel("Vorschlag \(series.displayName) bestätigen")
            Button("Nicht anzeigen") {
                Task { await model.dismissSuggestion(series) }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .accessibilityLabel("Vorschlag \(series.displayName) ausblenden")
        }
        .padding(.horizontal, AppSpacing.m)
        .padding(.vertical, AppSpacing.s)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vorschlag für \(series.displayName)")
        #else
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            HStack(spacing: AppSpacing.s) {
                IconTile(systemName: "sparkles", color: AppPalette.brand, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(series.displayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text("\(FixkostenPresentation.suggestionSubtitle(cadence: series.cadence.displayName, occurrenceCount: series.occurrences.count)) · \(model.accountLabel(for: series))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: AppSpacing.s)
                MoneyText(money: Money(amount: series.medianAmount, currency: series.currency))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            HStack(spacing: AppSpacing.s) {
                Button("Bestätigen") {
                    Task { await model.confirmSuggestion(series, categoryID: series.categoryID) }
                }
                .secondaryActionStyle()
                .controlSize(.small)
                .accessibilityLabel("Vorschlag \(series.displayName) bestätigen")
                Button("Nicht anzeigen") {
                    Task { await model.dismissSuggestion(series) }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel("Vorschlag \(series.displayName) ausblenden")
            }
            .padding(.leading, 30 + AppSpacing.s)
        }
        .padding(.horizontal, AppSpacing.m)
        .padding(.vertical, AppSpacing.s)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vorschlag für \(series.displayName)")
        #endif
    }

    private func commitmentRow(_ row: FixkostenOverviewRow) -> some View {
        HStack(spacing: AppSpacing.m) {
            IconTile(systemName: row.status.tileSymbol, color: row.status.color, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                // Der Status steht rechts unter dem Betrag: zu dritt passt die
                // Zeile auf dem iPhone nicht in eine Zeile.
                Text("\(row.commitment.cadence.displayName) · \(row.nextDate.map { AppDateFormatter.day($0) } ?? String(localized: "kein Termin"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if model.orphanedCommitmentIDs.contains(row.id) {
                    Label("Konto nicht mehr vorhanden: Zahlungen werden nicht erkannt", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            VStack(alignment: .trailing, spacing: 2) {
                Text(PrivacyAwareMoney.decimalString(row.signedAmount, currency: row.currency, privacy: privacyState))
                    .font(AppTypography.amount.monospacedDigit())
                    .foregroundStyle(row.direction == .income ? AppPalette.positive : .primary)
                Text(row.statusTitle)
                    .font(.caption)
                    .foregroundStyle(row.status.color)
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(commitmentAccessibilityLabel(row))
    }

    private func commitmentAccessibilityLabel(_ row: FixkostenOverviewRow) -> String {
        let amount = PrivacyAwareMoney.accessibilityLabel(row.signedAmount, currency: row.currency, privacy: privacyState)
        let cadence = row.commitment.cadence.displayName
        let status = row.statusTitle
        return model.orphanedCommitmentIDs.contains(row.id)
            ? String(localized: "\(row.name), \(amount), \(cadence), \(status), Konto nicht mehr vorhanden")
            : "\(row.name), \(amount), \(cadence), \(status)"
    }

    private func formattedSummaryAmount(_ amount: Decimal) -> String {
        PrivacyAwareMoney.decimalString(
            amount,
            currency: dependencies.baseCurrency,
            privacy: privacyState
        )
    }

    private var recurringCurrencyNotice: String? {
        guard !model.summary.foreignCurrencies.isEmpty else { return nil }
        let currencies = model.summary.foreignCurrencies.map(\.rawValue).joined(separator: ", ")
        return String(localized: "Fremdwährungen (\(currencies)) werden getrennt ausgewiesen.")
    }
}

enum FixkostenOverviewFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case open
    case paid
    case paused
    case income

    var id: Self { self }

    var title: String {
        switch self {
        case .all: String(localized: "Alle")
        case .open: String(localized: "Offen")
        case .paid: String(localized: "Bezahlt")
        case .paused: String(localized: "Pausiert")
        case .income: String(localized: "Einnahmen")
        }
    }
}

enum FixkostenOverviewStatus: Int, Comparable, Sendable {
    case open
    case partial
    case paid
    case paused

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var systemImage: String {
        switch self {
        case .open: "calendar.circle"
        case .partial: "circle.lefthalf.filled"
        case .paid: "checkmark.circle.fill"
        case .paused: "pause.circle.fill"
        }
    }

    /// Symbol ohne eigenen Kreis, für die runde Symbolkachel einer Zeile.
    var tileSymbol: String {
        switch self {
        case .open: "calendar"
        case .partial: "circle.lefthalf.filled"
        case .paid: "checkmark"
        case .paused: "pause.fill"
        }
    }

    var color: Color {
        switch self {
        case .open: AppPalette.warning
        case .partial: AppPalette.warning
        case .paid: AppPalette.positive
        case .paused: .secondary
        }
    }

    var tone: AppTone {
        switch self {
        case .open, .partial: .warning
        case .paid: .positive
        case .paused: .neutral
        }
    }
}

struct FixkostenOverviewRow: Identifiable, Sendable {
    let commitment: RecurringCommitment
    let nextDate: Date?
    let status: FixkostenOverviewStatus

    var id: RecurringCommitment.ID { commitment.id }
    var name: String { commitment.name }
    var direction: RecurringCommitment.Direction { commitment.direction }
    var currency: CurrencyCode { commitment.currency }
    var signedAmount: Decimal { direction == .expense ? -commitment.expectedAmount : commitment.expectedAmount }
    var dateSortValue: Date { nextDate ?? .distantFuture }
    var cadenceSortValue: String { commitment.cadence.displayName }
    var directionSortValue: String { commitment.direction.displayName }
    var statusSortValue: Int { status.rawValue }
    var statusTitle: String {
        switch status {
        case .open: direction == .income ? String(localized: "Erwartet") : String(localized: "Offen")
        case .partial: String(localized: "Teilweise bezahlt")
        case .paid: direction == .income ? String(localized: "Eingegangen") : String(localized: "Bezahlt")
        case .paused: String(localized: "Pausiert")
        }
    }

    init(
        commitment: RecurringCommitment,
        resolution: RecurringOccurrenceResolution?,
        nextDate: Date?
    ) {
        self.commitment = commitment
        self.nextDate = nextDate
        if commitment.status == .paused {
            status = .paused
        } else if let resolution,
                  !resolution.scheduled.isEmpty,
                  resolution.scheduled.allSatisfy(\.isPaid),
                  resolution.openAmount == 0 {
            status = .paid
        } else if let resolution,
                  resolution.paidCount > 0,
                  resolution.openAmount > 0 {
            status = .partial
        } else {
            status = .open
        }
    }

    /// Kompatibilität für bestehende reine Presentation-Tests. Die echte
    /// App leitet den Status occurrence-basiert über `resolution` ab.
    init(commitment: RecurringCommitment, isPaid: Bool, nextDate: Date?) {
        self.commitment = commitment
        self.nextDate = nextDate
        if commitment.status == .paused {
            status = .paused
        } else {
            status = isPaid ? .paid : .open
        }
    }
}

/// Manuelle Erfassung (#112): Name, Richtung, Turnus, Betrag, Kategorie,
/// optional Händler. Laden und Speichern liegen im `FixkostenCreateModel`.
struct FixkostenCreateSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasRecurringCommitmentRepository & HasTransactionRepository

    let dependencies: Dependencies
    let onSaved: () -> Void

    @State private var model: FixkostenCreateModel
    @Environment(\.dismiss) private var dismiss

    init(dependencies: Dependencies, onSaved: @escaping () -> Void) {
        self.dependencies = dependencies
        self.onSaved = onSaved
        _model = State(initialValue: FixkostenCreateModel(dependencies: dependencies))
    }

    private struct SuggestionInput: Equatable {
        let direction: RecurringCommitment.Direction
        let amount: Decimal?
    }

    var body: some View {
        @Bindable var model = model
        AdaptiveSheet(title: FixkostenPresentation.creationTitle(for: model.direction)) {
            Form {
                Section {
                    TextField("Name (z. B. Miete, Spotify)", text: $model.name)
                    DecimalInputField(title: String(localized: "Betrag (z. B. 10,99)"), value: $model.amount)
                    Picker("Richtung", selection: $model.direction) {
                        ForEach(RecurringCommitment.Direction.allCases, id: \.self) { direction in
                            Text(direction.displayName).tag(direction)
                        }
                    }
                    Picker("Turnus", selection: $model.cadence) {
                        ForEach(RecurringCommitment.Cadence.allCases, id: \.self) { cadence in
                            Text(cadence.displayName).tag(cadence)
                        }
                    }
                    DatePicker(
                        selection: $model.nextExpectedDate,
                        displayedComponents: .date
                    ) {
                        model.direction == .expense
                            ? Text("Start-/nächstes Fälligkeitsdatum")
                            : Text("Start-/nächstes Eingangsdatum")
                    }
                    CategorySelectionPicker(
                        title: String(localized: "Kategorie"),
                        selection: $model.categoryID,
                        categories: model.leafCategories,
                        dependencies: dependencies
                    )
                } header: {
                    model.direction == .expense ? Text("Zahlungsplan") : Text("Wiederkehrende Einnahme")
                }

                Section {
                    Picker("Händler", selection: $model.merchantKey) {
                        Text("Keiner (nur über den Betrag)").tag(String?.none)
                        ForEach(model.merchantSuggestions) { suggestion in
                            Text("\(suggestion.label) (\(suggestion.count)×)").tag(String?.some(suggestion.merchantKey))
                        }
                    }
                    .accessibilityIdentifier("fixkosten-create-merchant")
                } footer: {
                    Text("Mit Händler ordnet die App spätere Zahlungen sicher zu. Ohne Händler zählt eine Transaktion mit gleichem Betrag als bezahlt.")
                }

                if let errorMessage = model.actionError {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.critical)
                }
            }
            .financeFormStyle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        Task {
                            if await model.save() {
                                onSaved()
                                dismiss()
                            }
                        }
                    }
                    .disabled(!model.canSave)
                }
            }
            .task { await model.loadCategories() }
            .task(id: SuggestionInput(direction: model.direction, amount: model.amount)) {
                // Kurz warten, damit nicht jede Ziffer eine Abfrage auslöst.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await model.loadMerchantSuggestions()
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, maxWidth: 540, minHeight: 390, idealHeight: 450, maxHeight: 560)
        #endif
    }
}

/// Zustand und Speichern des Anlegen-Formulars (Rule 1: keine
/// Persistenz in der View).
@MainActor
@Observable
final class FixkostenCreateModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasRecurringCommitmentRepository & HasTransactionRepository

    private let dependencies: Dependencies

    var name = ""
    var direction: RecurringCommitment.Direction = .expense
    var cadence: RecurringCommitment.Cadence = .monthly
    var amount: Decimal?
    var categoryID: UUID?
    var nextExpectedDate = Date()
    var merchantKey: String?
    private(set) var leafCategories: [Category] = []
    private(set) var merchantSuggestions: [ManualCommitmentMerchantSuggestions.Suggestion] = []
    private(set) var actionError: String?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (amount ?? 0) > 0
    }

    func loadCategories() async {
        do {
            let all = try await dependencies.categoryRepository.categories()
            leafCategories = all
                .filter { category in !all.contains { $0.parentID == category.id } }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            actionError = String(localized: "Kategorien konnten nicht geladen werden.")
        }
    }

    func loadMerchantSuggestions(now: Date = Date()) async {
        var query = TransactionQuery()
        query.dateInterval = Calendar.current.date(byAdding: .day, value: -120, to: now).map { DateInterval(start: $0, end: now) }
        guard let recent = try? await dependencies.transactionRepository.transactions(matching: query) else { return }
        let suggestions = ManualCommitmentMerchantSuggestions.suggest(
            direction: direction,
            amount: amount,
            currency: dependencies.baseCurrency,
            transactions: recent,
            now: now
        )
        merchantSuggestions = suggestions
        if let merchantKey, !suggestions.contains(where: { $0.merchantKey == merchantKey }) {
            self.merchantKey = nil
        }
    }

    /// Speichert den Plan; `true` bei Erfolg.
    func save() async -> Bool {
        guard let amount, amount > 0 else {
            actionError = String(localized: "Bitte einen gültigen positiven Betrag eingeben.")
            return false
        }
        let draft = RecurringCommitmentDraft(
            name: name.trimmingCharacters(in: .whitespaces),
            direction: direction,
            cadence: cadence,
            categoryID: categoryID,
            nextExpectedDate: nextExpectedDate,
            amount: amount,
            merchantKey: merchantKey
        )
        let commitment = draft.newCommitment(currency: dependencies.baseCurrency)
        do {
            try await dependencies.recurringCommitmentRepository.upsert([commitment])
            dependencies.changeTracker.markChanged()
            actionError = nil
            return true
        } catch {
            actionError = String(localized: "Speichern fehlgeschlagen.")
            return false
        }
    }
}

enum FixkostenPresentation {
    /// Gruppen der iPhone-Liste: nach Zeit statt nach Status-Filter.
    enum MobileGroup: Int, CaseIterable, Sendable {
        case overdue, thisWeek, later, done, other, paused

        var title: String {
            switch self {
            case .overdue: String(localized: "Überfällig")
            case .thisWeek: String(localized: "Diese Woche")
            case .later: String(localized: "Später")
            case .done: String(localized: "Erledigt diesen Monat")
            case .other: String(localized: "Weitere")
            case .paused: String(localized: "Pausiert")
            }
        }
    }

    struct MobileItem: Identifiable, Sendable {
        let row: FixkostenOverviewRow
        /// Termin, der in dieser Gruppe gilt (erledigte Einträge: keiner,
        /// damit „bezahlt“ nie neben dem nächsten Termin steht).
        let date: Date?
        var id: UUID { row.id }
    }

    /// Tagesgruppe für kommende Termine: verhindert doppelte Datumszeilen bei
    /// mehreren Zahlungen am selben Tag und trennt den aktuellen Monatsstand
    /// von Terminen im Folgemonat.
    struct UpcomingSection: Identifiable, Sendable {
        enum Kind: Hashable, Sendable {
            case overdue
            case day(Date)
            case undated
        }

        let kind: Kind
        let items: [MobileItem]

        var id: Kind { kind }
        var isOverdue: Bool { kind == .overdue }

        func title(
            now: Date = Date(),
            calendar: Calendar = .current,
            locale: Locale = .current
        ) -> String {
            switch kind {
            case .overdue:
                return String(localized: "Überfällig")
            case .day(let date):
                return AppDateFormatter.relativeShortDay(date, now: now, calendar: calendar, locale: locale)
            case .undated:
                return String(localized: "Ohne Termin")
            }
        }
    }

    /// Kommende Termine für den Plan-Tab: überfällig zuerst, danach nach Tag
    /// gebündelt, begrenzt auf `limit` Einträge insgesamt.
    static func planUpcomingSections(
        rows: [FixkostenOverviewRow],
        upcoming: [FixkostenModel.UpcomingEntry],
        limit: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [UpcomingSection] {
        let limited = mobileGroups(rows: rows, upcoming: upcoming, now: now, calendar: calendar)
            .filter { [.overdue, .thisWeek, .later].contains($0.group) }
            .flatMap { group in group.items.map { (group: group.group, item: $0) } }
            .prefix(limit)

        var sections: [UpcomingSection] = []
        var overdueItems: [MobileItem] = []
        var scheduledItems: [MobileItem] = []

        for entry in limited {
            if entry.group == .overdue {
                overdueItems.append(entry.item)
            } else {
                scheduledItems.append(entry.item)
            }
        }
        if !overdueItems.isEmpty {
            sections.append(UpcomingSection(kind: .overdue, items: overdueItems))
        }
        sections.append(contentsOf: daySections(for: scheduledItems, calendar: calendar))
        return sections
    }

    /// Gruppiert bereits sortierte Einträge nach Kalendertag.
    static func daySections(
        for items: [MobileItem],
        calendar: Calendar = .current
    ) -> [UpcomingSection] {
        var order: [UpcomingSection.Kind] = []
        var grouped: [UpcomingSection.Kind: [MobileItem]] = [:]
        for item in items {
            let kind: UpcomingSection.Kind = item.date.map { .day(calendar.startOfDay(for: $0)) } ?? .undated
            if grouped[kind] == nil {
                order.append(kind)
            }
            grouped[kind, default: []].append(item)
        }
        return order.compactMap { kind in
            grouped[kind].map { UpcomingSection(kind: kind, items: $0) }
        }
    }

    /// Ordnet jeden Eintrag genau einer Gruppe zu. Offene Einträge nach ihrem
    /// nächsten offenen Termin (bis 7 Tage: diese Woche), erledigte ohne Datum.
    static func mobileGroups(
        rows: [FixkostenOverviewRow],
        upcoming: [FixkostenModel.UpcomingEntry],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [(group: MobileGroup, items: [MobileItem])] {
        let weekEnd = calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: now)) ?? now
        var firstUpcoming: [UUID: FixkostenModel.UpcomingEntry] = [:]
        for entry in upcoming.sorted(by: { $0.scheduledDate < $1.scheduledDate }) where firstUpcoming[entry.commitment.id] == nil {
            firstUpcoming[entry.commitment.id] = entry
        }
        var buckets: [MobileGroup: [MobileItem]] = [:]
        for row in rows {
            let group: MobileGroup
            var date: Date? = row.nextDate
            if row.status == .paused {
                group = .paused
            } else if let entry = firstUpcoming[row.id] {
                date = entry.scheduledDate
                group = entry.isOverdue ? .overdue : (entry.scheduledDate < weekEnd ? .thisWeek : .later)
            } else if row.status == .paid {
                group = .done
                date = nil
            } else {
                group = .other
            }
            buckets[group, default: []].append(MobileItem(row: row, date: date))
        }
        return MobileGroup.allCases.compactMap { group in
            guard let items = buckets[group], !items.isEmpty else { return nil }
            let sorted = items.sorted { lhs, rhs in
                switch (lhs.date, rhs.date) {
                case let (l?, r?): return l < r
                case (nil, _?): return false
                case (_?, nil): return true
                default: return lhs.row.name.localizedStandardCompare(rhs.row.name) == .orderedAscending
                }
            }
            return (group, sorted)
        }
    }

    static func filtered(
        _ rows: [FixkostenOverviewRow],
        filter: FixkostenOverviewFilter,
        searchText: String
    ) -> [FixkostenOverviewRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            let matchesFilter: Bool
            switch filter {
            case .all: matchesFilter = true
            case .open:
                matchesFilter = row.direction == .expense && (row.status == .open || row.status == .partial)
            case .paid: matchesFilter = row.status == .paid
            case .paused: matchesFilter = row.status == .paused
            case .income: matchesFilter = row.direction == .income
            }
            return matchesFilter && (query.isEmpty || row.name.localizedCaseInsensitiveContains(query))
        }
    }

    static func creationTitle(for direction: RecurringCommitment.Direction) -> String {
        switch direction {
        case .expense: String(localized: "Neuer Zahlungsplan")
        case .income: String(localized: "Neue wiederkehrende Einnahme")
        }
    }

    static func suggestionSubtitle(cadence: String, occurrenceCount: Int) -> String {
        String(localized: "\(cadence) · \(occurrenceCount)× erkannt")
    }
}
