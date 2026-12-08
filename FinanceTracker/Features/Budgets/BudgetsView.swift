import SwiftUI

struct BudgetsView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasRecurringCommitmentRepository & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    let dependencies: Dependencies
    @Environment(\.isWorkspaceActive) private var isWorkspaceActive
    @State private var model: BudgetsModel
    @State private var budgetPendingDeletion: Budget?
    @State private var activeSheet: BudgetSheet?
    @State private var filter: BudgetOverviewFilter = .all
    /// Schmal entfallen „Verbrauch" und „Prognose", damit Fortschritt und
    /// Rest lesbar bleiben (die Summen stehen in der Karte darüber).
    @State private var tableWidth: CGFloat = 1000
    static let projectionColumnMinTableWidth: CGFloat = 700
    /// iOS: Suche und Statusfilter erst ab so vielen Budgets.
    static let mobileFilterMinimumCount = 8
    @State private var searchText = ""
    @State private var selectedBudgetID: Budget.ID?
    @State private var showsInspector = false
    @State private var sortOrder = [KeyPathComparator(\BudgetOverviewRow.name)]
    @Environment(PrivacyPresentationState.self) private var privacyState

    private enum BudgetSheet: Identifiable {
        case add
        case edit(Budget)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let budget): "edit-\(budget.id.uuidString)"
            }
        }
    }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
        _model = State(initialValue: BudgetsModel(dependencies: dependencies))
    }

    var body: some View {
        Group {
            switch ScreenState(load: model.loadState, hasContent: !model.progresses.isEmpty) {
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
        .accessibilityIdentifier("screen-ready-budgets")
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !model.progresses.isEmpty, let errorMessage = model.loadState.failureMessage {
                    InlineNotice(message: errorMessage, title: String(localized: "Budgets konnten nicht neu geladen werden"), tone: .critical)
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.bottom, AppSpacing.s)
                }
                if let actionError = model.actionError {
                    InlineNotice(message: actionError, tone: .critical, onDismiss: { model.dismissActionError() })
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.bottom, AppSpacing.s)
                }
                if let warning = model.salaryCycleFallbackWarning {
                    InlineNotice(message: warning, tone: .information)
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.bottom, AppSpacing.s)
                        .accessibilityIdentifier("salary-cycle-fallback-warning")
                }
            }
        }
        .workspaceNavigationTitle(String(localized: "Budgets"))
        .workspaceHeading(
            String(localized: "Budgets"),
            eyebrow: String(localized: "Planung")
        )
        .workspaceCanvas()
        .workspaceToolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    activeSheet = .add
                } label: {
                    Label("Budget hinzufügen", systemImage: "plus")
                }
                .accessibilityLabel(Text("Budget hinzufügen"))
                .accessibilityIdentifier("Budget hinzufügen")
                .help("Neues Budget anlegen")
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
                .help(showsInspector ? String(localized: "Budgetdetails ausblenden") : String(localized: "Budgetdetails einblenden"))
            }
            #endif
        }
        .reloadWhenVisible(revision: model.dataRevision) { await model.load() }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .add:
                AddBudgetSheet(dependencies: dependencies) {
                    Task { await model.load() }
                }
            case .edit(let budget):
                AddBudgetSheet(dependencies: dependencies, editing: budget) {
                    Task { await model.load() }
                }
            }
        }
        .confirmationDialog(
            "Budget löschen?",
            isPresented: Binding(
                get: { budgetPendingDeletion != nil },
                set: { if !$0 { budgetPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Löschen", role: .destructive) {
                if let budget = budgetPendingDeletion {
                    if selectedBudgetID == budget.id {
                        selectedBudgetID = nil
                    }
                    Task { await model.delete(budget) }
                }
                budgetPendingDeletion = nil
            }
            Button("Abbrechen", role: .cancel) { budgetPendingDeletion = nil }
        } message: {
            if budgetPendingDeletion?.isSalaryCycle == true {
                Text("Das Limit pro Gehaltszyklus für diese Kategorie wird entfernt.")
            } else {
                Text("Das monatliche Limit für diese Kategorie wird entfernt.")
            }
        }
        .onChange(of: model.progresses) { _, progresses in
            guard let selectedBudgetID,
                  !progresses.contains(where: { $0.id == selectedBudgetID }) else { return }
            self.selectedBudgetID = nil
        }
        .onDisappear {
            // Ein offener innerer Inspector darf beim Wechsel des äußeren
            // NavigationSplitView-Tabs nicht dessen Sidebar verdrängen.
            showsInspector = false
            selectedBudgetID = nil
        }
    }

    private var rows: [BudgetOverviewRow] {
        model.progresses.map { BudgetOverviewRow($0) }
    }

    private var visibleRows: [BudgetOverviewRow] {
        BudgetOverviewPresentation.filtered(rows, filter: filter, searchText: searchText)
            .sorted(using: sortOrder)
    }

    private var selectedProgress: BudgetProgress? {
        guard let selectedBudgetID else { return nil }
        return model.progresses.first { $0.id == selectedBudgetID }
    }

    #if os(macOS)
    private var macWorkspace: some View {
        DetailPaneLayout(
            isPresented: isWorkspaceActive && showsInspector,
            paneWidth: 320,
            paneAccessibilityLabel: String(localized: "Budgetdetails")
        ) {
            VStack(spacing: AppSpacing.m) {
                summaryBar
                filterBar
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                budgetTable
                    // Leere Streifen unter wenigen Budgets sahen wie ein
                    // hängender Ladezustand aus.
                    .alternatingRowBackgrounds(.disabled)
                    .tableCard()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } pane: {
            budgetInspector
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("screen-ready-budgets")

    }

    @ViewBuilder
    private var budgetInspector: some View {
        if let progress = selectedProgress {
            BudgetDetailSheet(
                progress: progress,
                dependencies: dependencies,
                onEdit: { activeSheet = .edit(progress.budget) }
            )
            .id(progress)
        } else {
            ContentUnavailableView(
                "Kein Budget ausgewählt",
                systemImage: "sidebar.right",
                description: Text("Wähle ein Budget in der Tabelle aus, um Details zu sehen.")
            )
        }
    }

    private var budgetTable: some View {
        Table(visibleRows, selection: $selectedBudgetID, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { row in
                budgetNameCell(row)
            }
            .width(min: 100, ideal: 120)
            TableColumn("Fortschritt", value: \.statusSortOrder) { row in
                HStack(spacing: AppSpacing.s) {
                    FinanceProgressBar(fraction: row.progress.fraction, tone: row.status.tone, height: 6)
                    Text(BentoDashboardContent.percentText(spent: row.progress.spent, limit: row.progress.effectiveLimit))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(row.status.tone.foregroundColor)
                        .frame(width: 44, alignment: .trailing)
                }
            }
            .width(min: 110, ideal: 120)
            if tableWidth >= Self.projectionColumnMinTableWidth {
                TableColumn("Verbrauch", value: \.spent) { row in
                    amountCell(row.spent, currency: row.currency)
                }
                .width(min: 88, ideal: 100, max: 150)
            }
            TableColumn("Rest / Überschreitung", value: \.signedRemaining) { row in
                VStack(alignment: .trailing, spacing: 1) {
                    amountCell(abs(row.signedRemaining), currency: row.currency)
                    (row.signedRemaining < 0 ? Text("überschritten") : Text("verbleibend"))
                        .font(.caption2)
                        .foregroundStyle(row.signedRemaining < 0 ? AppPalette.critical : Color.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 96, ideal: 110, max: 170)
            if tableWidth >= Self.projectionColumnMinTableWidth {
                TableColumn("Prognose", value: \.projectionSortValue) { row in
                    if let projection = row.projection {
                        amountCell(projection, currency: row.currency)
                    } else {
                        Text("Noch nicht verfügbar")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .width(min: 88, ideal: 100, max: 150)
            }
            TableColumn("Zeitraum / Status", value: \.statusSortOrder) { row in
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.periodLabel)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .help(row.periodLabel)
                    StatusBadge(
                        title: row.status.title,
                        tone: row.status.tone,
                        systemImage: row.status.systemImage
                    )
                }
            }
            .width(min: 100, ideal: 120)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tableWidth = $0 }
        .onChange(of: selectedBudgetID) { _, selection in
            if selection != nil {
                showsInspector = true
            }
        }
        .onDeleteCommand {
            guard let progress = selectedProgress else { return }
            budgetPendingDeletion = progress.budget
        }
        .accessibilityLabel("Budgettabelle")
    }

    private func budgetNameCell(_ row: BudgetOverviewRow) -> some View {
        HStack(spacing: AppSpacing.s) {
            IconTile(systemName: row.progress.budget.systemIconName, color: row.status.tone.foregroundColor, size: 24)
            Text(row.name)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .accessibilityIdentifier("budget-row-\(row.name)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Budget \(row.name)")
        .contextMenu {
            Button("Bearbeiten") {
                activeSheet = .edit(row.progress.budget)
            }
            Button("Löschen", role: .destructive) {
                budgetPendingDeletion = row.progress.budget
            }
        }
    }
    #endif

    #if os(iOS)
    /// iPhone: eine Zeile Überblick ohne Karte, darunter die Budgets –
    /// überschrittene und gefährdete zuerst. Kein Summen-Raster, keine Suche.
    private var mobileList: some View {
        let rows = sortedMobileRows
        return List {
            Section {
                BudgetsHeadline(model: model)
                    .padding(.bottom, AppSpacing.l)
                    .plainListRow()
            }
            Section {
                ForEach(rows) { row in
                    NavigationLink {
                        BudgetDetailSheet(
                            progress: row.progress,
                            dependencies: dependencies,
                            onEdit: { activeSheet = .edit(row.progress.budget) }
                        )
                    } label: {
                        BudgetPlanRow(row: row, category: model.primaryCategory(for: row.progress))
                    }
                    .plainListRow()
                    .accessibilityIdentifier("budget-row-\(row.name)")
                    .swipeActions(edge: .trailing) {
                        Button("Löschen", role: .destructive) {
                            budgetPendingDeletion = row.progress.budget
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationLinkIndicatorVisibility(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(AppPalette.plainCanvas)
        .syncRefreshable { await model.load() }
    }

    private var sortedMobileRows: [BudgetOverviewRow] {
        BudgetOverviewPresentation.attentionOrder(rows)
    }
    #endif

    private var emptyList: some View {
        EmptyStateView(
            title: String(localized: "Noch keine Budgets"),
            message: String(localized: "Lege Limits für Kategorien fest."),
            systemImage: "chart.bar.fill"
        ) {
            Button("Erstes Budget hinzufügen") { activeSheet = .add }
                .primaryActionStyle()
        }
    }

    private var summaryBar: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            PlanningSummaryHero(
                title: String(localized: "Verbraucht in allen Budgets"),
                value: money(model.totalSpent),
                caption: model.totalCarriedOver > 0
                    ? String(localized: "von \(money(model.totalLimit)) Limit, davon \(money(model.totalCarriedOver)) Übertrag")
                    : String(localized: "von \(money(model.totalLimit)) geplantem Limit"),
                systemImage: "chart.pie.fill",
                progress: budgetUsageProgress,
                metrics: budgetSummaryMetrics,
                notice: budgetCurrencyNotice
            )
            // Kursstatus nur, wenn er Aufmerksamkeit braucht (veraltet,
            // fehlend); den Normalfall zeigen die Einstellungen.
            if let fxSnapshot = model.fxSnapshot, FXRateStatusPresentation.isWarning(fxSnapshot) {
                FXRateStatusView(snapshot: fxSnapshot, isLoading: model.fxIsLoading)
            }
        }
        #if os(macOS)
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        #endif
        .accessibilityLabel("Budgetübersicht")
    }

    private var budgetSummaryMetrics: [PlanningSummaryMetric] {
        [
            PlanningSummaryMetric(label: String(localized: "Budgets"), value: "\(model.progresses.count)"),
            PlanningSummaryMetric(
                label: String(localized: "Gefährdet"),
                value: "\(rows.filter { $0.status == .atRisk }.count)",
                valueColor: rows.contains { $0.status == .atRisk } ? AppPalette.warning : .secondary
            ),
            PlanningSummaryMetric(
                label: String(localized: "Überschritten"),
                value: "\(rows.filter { $0.status == .over }.count)",
                valueColor: rows.contains { $0.status == .over } ? AppPalette.critical : .secondary
            )
        ]
    }

    private var filterBar: some View {
        FilterBar(searchText: $searchText, searchPrompt: String(localized: "Budgets suchen")) {
            Picker(selection: $filter) {
                ForEach(BudgetOverviewFilter.allCases) { filter in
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
            .accessibilityLabel("Budgets nach Status filtern")
        }
    }

    private var budgetUsageProgress: Double? {
        guard model.totalLimit > 0 else { return nil }
        return NSDecimalNumber(decimal: model.totalSpent / model.totalLimit).doubleValue
    }

    private var budgetCurrencyNotice: String? {
        var parts: [String] = []
        if !model.foreignBudgetCurrencies.isEmpty {
            let currencies = model.foreignBudgetCurrencies.map(\.rawValue).joined(separator: ", ")
            parts.append(String(localized: "\(currencies) wird getrennt ausgewiesen."))
        }
        // Ohne Referenzkurs ausgeschlossene Buchungen sichtbar machen,
        // sonst sieht das Budget grundlos gesund aus.
        if !model.unconvertibleCurrencies.isEmpty {
            let currencies = model.unconvertibleCurrencies.map(\.rawValue).joined(separator: ", ")
            parts.append(String(localized: "Buchungen in \(currencies) fehlen im Verbrauch (kein Referenzkurs)."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func amountCell(_ amount: Decimal, currency: CurrencyCode) -> some View {
        Text(PrivacyAwareMoney.decimalString(amount, currency: currency, privacy: privacyState))
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(amount, currency: currency, privacy: privacyState))
    }

    private func money(_ amount: Decimal) -> String {
        PrivacyAwareMoney.decimalString(amount, currency: model.currency, privacy: privacyState)
    }
}

struct BudgetProgressRow: View {
    let row: BudgetOverviewRow
    @Environment(PrivacyPresentationState.self) private var privacyState

    private var savingsGoal: SavingsGoalProgress? {
        SavingsGoalCalculator().goalProgress(for: row.progress)
    }

    /// „Im Plan“ ist der Normalfall und steht nicht eigens da; nur
    /// Abweichungen bekommen einen Status.
    @ViewBuilder
    private var statusText: some View {
        if row.status != .onTrack {
            Label(row.status.title, systemImage: row.status.systemImage)
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.medium))
                .foregroundStyle(row.status.color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func header(statusBeside: Bool) -> some View {
        HStack(spacing: AppSpacing.m) {
            IconTile(systemName: row.progress.budget.systemIconName, color: row.status.color, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(statusBeside ? 1 : 2)
                    .fixedSize(horizontal: statusBeside, vertical: false)
                Text(row.periodLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !statusBeside { statusText }
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            if statusBeside { statusText }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            // Passt der Status nicht neben den ungekürzten Namen (große
            // Schrift), rückt er unter den Zeitraum.
            ViewThatFits(in: .horizontal) {
                header(statusBeside: true)
                header(statusBeside: false)
            }
            FinanceProgressBar(fraction: row.progress.fraction, tone: row.status.tone, height: 6, marker: row.paceMarker)
            HStack(spacing: 4) {
                Text(PrivacyAwareMoney.decimalString(row.spent, currency: row.currency, privacy: privacyState))
                Text("von")
                    .foregroundStyle(.secondary)
                Text(PrivacyAwareMoney.decimalString(row.progress.effectiveLimit, currency: row.currency, privacy: privacyState))
                Spacer(minLength: AppSpacing.s)
                Text(BentoDashboardContent.percentText(spent: row.progress.spent, limit: row.progress.effectiveLimit))
                    .fontWeight(.semibold)
                    .foregroundStyle(row.status == .onTrack ? Color.secondary : row.status.color)
            }
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            if let savingsGoal {
                HStack {
                    Image(systemName: "target")
                        .foregroundStyle(.secondary)
                    Text("Sparziel \(PrivacyAwareMoney.decimalString(savingsGoal.saved, currency: savingsGoal.currency, privacy: privacyState)) von \(PrivacyAwareMoney.decimalString(savingsGoal.target, currency: savingsGoal.currency, privacy: privacyState))")
                    Spacer()
                    Text("\(Int(savingsGoal.fraction * 100)) %")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Sparziel \(Int(savingsGoal.fraction * 100)) Prozent erreicht")
            }
        }
        .padding(.vertical, AppSpacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(row.name), \(row.status.title), verbraucht \(PrivacyAwareMoney.accessibilityLabel(row.spent, currency: row.currency, privacy: privacyState))"
        )
    }
}

enum BudgetOverviewFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case onTrack
    case atRisk
    case over

    var id: Self { self }

    var title: String {
        switch self {
        case .all: String(localized: "Alle")
        case .onTrack: String(localized: "Im Plan")
        case .atRisk: String(localized: "Gefährdet")
        case .over: String(localized: "Überschritten")
        }
    }
}

enum BudgetOverviewStatus: Int, Comparable, Sendable {
    case onTrack
    case atRisk
    case over

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .onTrack: String(localized: "Im Plan")
        case .atRisk: String(localized: "Gefährdet")
        case .over: String(localized: "Überschritten")
        }
    }

    var systemImage: String {
        switch self {
        case .onTrack: "checkmark.circle.fill"
        case .atRisk: "exclamationmark.circle.fill"
        case .over: "exclamationmark.triangle.fill"
        }
    }

    var color: Color { tone.foregroundColor }

    var tone: AppTone {
        switch self {
        case .onTrack: .onTrack
        case .atRisk: .warning
        case .over: .critical
        }
    }
}

struct BudgetOverviewRow: Identifiable, Sendable {
    let progress: BudgetProgress
    let projection: Decimal?
    let status: BudgetOverviewStatus

    var id: Budget.ID { progress.id }
    var name: String { progress.budget.name }
    var spent: Decimal { progress.spent }
    var currency: CurrencyCode { progress.currency }
    var signedRemaining: Decimal { progress.effectiveLimit - progress.spent }
    var projectionSortValue: Decimal { projection ?? -1 }
    var statusSortOrder: Int { status.rawValue }
    var periodLabel: String { BudgetOverviewPresentation.periodRange(progress.period) }
    /// Wo der Verbrauch bei gleichmäßigem Ausgeben heute stünde (0…1).
    let paceMarker: Double?

    init(_ progress: BudgetProgress, now: Date = Date(), calendar: Calendar = .current) {
        self.progress = progress
        paceMarker = BudgetOverviewPresentation.expectedFraction(for: progress, now: now, calendar: calendar)
        let projection = BudgetOverviewPresentation.projection(for: progress, now: now, calendar: calendar)
        self.projection = projection
        if progress.isOverBudget {
            status = .over
        } else if let projection, projection > progress.effectiveLimit {
            status = .atRisk
        } else {
            status = .onTrack
        }
    }
}

enum BudgetOverviewPresentation {
    static func filtered(
        _ rows: [BudgetOverviewRow],
        filter: BudgetOverviewFilter,
        searchText: String
    ) -> [BudgetOverviewRow] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            let matchesStatus: Bool
            switch filter {
            case .all: matchesStatus = true
            case .onTrack: matchesStatus = row.status == .onTrack
            case .atRisk: matchesStatus = row.status == .atRisk
            case .over: matchesStatus = row.status == .over
            }
            return matchesStatus && (query.isEmpty || row.name.localizedCaseInsensitiveContains(query))
        }
    }

    static func periodType(for budget: Budget) -> String {
        switch budget.periodPolicy {
        case .calendarMonth: String(localized: "Kalendermonat")
        case .salaryCycle: String(localized: "Gehalt zu Gehalt")
        }
    }

    static func periodRange(_ period: DateInterval, calendar: Calendar = .current) -> String {
        let inclusiveEnd = max(period.start, calendar.date(byAdding: .day, value: -1, to: period.end) ?? period.end)
        // Kompakt und sprachgerecht („1.–31. Okt.", „Oct 1 – 31"); das Jahr
        // nur, wenn der Zeitraum nicht im laufenden Jahr liegt.
        let sameYear = calendar.isDate(period.start, equalTo: Date(), toGranularity: .year)
            && calendar.isDate(inclusiveEnd, equalTo: Date(), toGranularity: .year)
        let style = sameYear
            ? Date.IntervalFormatStyle().day().month(.abbreviated)
            : Date.IntervalFormatStyle().day().month(.abbreviated).year()
        return (period.start..<inclusiveEnd).formatted(style)
    }

    static func variance(for progress: BudgetProgress) -> Decimal {
        progress.isOverBudget
            ? progress.spent - progress.effectiveLimit
            : progress.remaining
    }

    /// Anteil des Zeitraums, der heute vergangen ist; `nil` außerhalb des
    /// Zeitraums. Dient als „heute“-Markierung auf dem Fortschrittsbalken.
    static func expectedFraction(
        for progress: BudgetProgress,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Double? {
        guard progress.period.containsHalfOpen(now) else { return nil }
        let counts = BudgetPeriodResolver().progress(in: progress.period, now: now, calendar: calendar)
        guard counts.totalDays > 0 else { return nil }
        return min(1, max(0, Double(counts.elapsedDays) / Double(counts.totalDays)))
    }

    /// Überschritten, dann gefährdet, dann im Plan; innerhalb nach Name.
    static func attentionOrder(_ rows: [BudgetOverviewRow]) -> [BudgetOverviewRow] {
        rows.sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status > rhs.status }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Verbleibende Tage des Zeitraums einschließlich heute; `nil` außerhalb.
    static func daysLeft(
        for progress: BudgetProgress,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Int? {
        guard progress.period.containsHalfOpen(now) else { return nil }
        let counts = BudgetPeriodResolver().progress(in: progress.period, now: now, calendar: calendar)
        return max(1, counts.totalDays - counts.elapsedDays + 1)
    }

    /// Was pro verbleibendem Tag noch ausgegeben werden kann (Decimal, nie
    /// negativ); `nil`, wenn nichts übrig ist oder der Zeitraum vorbei ist.
    static func remainingPerDay(
        for progress: BudgetProgress,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Decimal? {
        guard let days = daysLeft(for: progress, now: now, calendar: calendar), progress.remaining > 0 else { return nil }
        return progress.remaining / Decimal(days)
    }

    static func projection(
        for progress: BudgetProgress,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Decimal? {
        guard progress.period.containsHalfOpen(now), progress.spent > 0 else { return nil }
        let counts = BudgetPeriodResolver().progress(in: progress.period, now: now, calendar: calendar)
        guard counts.elapsedDays > 0 else { return nil }
        return BudgetProgress.projectedMonthEndSpent(
            spent: progress.spent,
            elapsedDays: counts.elapsedDays,
            totalDaysInMonth: counts.totalDays
        )
    }
}

#if os(iOS)
/// Kopf der Budgets (iPhone): was in allen Budgets der Basiswährung
/// zusammen noch übrig ist, der Gesamtverbrauch als Balken und wie lange
/// der Zeitraum noch läuft. Fremdwährungs-Budgets fließen nicht ein.
/// Die Zahl bleibt neutral; der Balken wird bei Überschreitung rot.
struct BudgetsHeadline: View {
    let model: BudgetsModel
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        let limit = model.totalLimit
        let spent = model.totalSpent
        let remaining = limit - spent
        let reference = model.progresses.first { $0.currency == model.currency }
        let days = reference.flatMap { BudgetOverviewPresentation.daysLeft(for: $0) }
        VStack(alignment: .leading, spacing: 4) {
            Text(remaining < 0 ? String(localized: "Insgesamt über Budget") : String(localized: "In den Budgets noch übrig"))
                .font(.body)
                .foregroundStyle(.secondary)
            HeroAmountText(value: abs(remaining), currency: model.currency)
            if limit > 0 {
                FinanceProgressBar(
                    fraction: NSDecimalNumber(decimal: spent / limit).doubleValue,
                    tone: .neutral,
                    height: 8,
                    marker: reference.flatMap { BudgetOverviewPresentation.expectedFraction(for: $0) },
                    fillColor: remaining < 0 ? AppPalette.critical : AppPalette.brand
                )
                .padding(.top, AppSpacing.s)
                .padding(.bottom, AppSpacing.xs)
                .accessibilityHidden(true)
            }
            Text("\(money(spent)) von \(money(limit)) ausgegeben")
                .font(.body)
                .foregroundStyle(.secondary)
            if let days {
                Text(contextLine(remaining: remaining, days: days))
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            if !model.foreignBudgetCurrencies.isEmpty || !model.unconvertibleCurrencies.isEmpty {
                Text("Ohne \((model.foreignBudgetCurrencies + model.unconvertibleCurrencies).map(\.rawValue).joined(separator: ", "))")
                    .font(.footnote)
                    .foregroundStyle(AppPalette.warning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func contextLine(remaining: Decimal, days: Int) -> String {
        let daysText = days == 1 ? String(localized: "noch 1 Tag") : String(localized: "noch \(days) Tage")
        guard remaining > 0, days > 1 else { return daysText }
        return String(localized: "\(daysText) · ≈ \(money(remaining / Decimal(days))) pro Tag")
    }

    private func money(_ value: Decimal) -> String {
        PrivacyAwareMoney.wholeString(value, currency: model.currency, privacy: privacyState)
    }
}

/// Budgetzeile (iPhone): Name und „verbraucht von Limit“ links, rechts
/// was übrig ist, darunter der Balken in der Pastellfarbe der Kategorie
/// mit „heute“-Markierung. Rot sind Betrag und Balken eines
/// überschrittenen Budgets, Ocker die Hochrechnung über dem Limit.
struct BudgetPlanRow: View {
    let row: BudgetOverviewRow
    var category: Category?
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                        .font(AppTypography.rowTitle)
                        .lineLimit(1)
                    Text(meta)
                        .font(AppTypography.rowMeta)
                        .foregroundStyle(row.status == .atRisk ? AppPalette.warning : Color.secondary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: AppSpacing.s)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(money(abs(remaining)))
                        .amountStyle()
                        .foregroundStyle(remaining < 0 ? AppPalette.critical : Color.primary)
                    Text(remaining < 0 ? String(localized: "drüber") : String(localized: "übrig"))
                        .font(AppTypography.rowMeta)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .fixedSize()
            }
            // Der Balken trägt die Farbe der Kategorie; überschritten wird er
            // rot, damit man es ohne Lesen erkennt.
            FinanceProgressBar(
                fraction: row.progress.fraction,
                tone: .neutral,
                height: 6,
                marker: (row.paceMarker ?? 0) < 0.97 ? row.paceMarker : nil,
                fillColor: remaining < 0 ? AppPalette.critical : (category?.colorToken.pastel ?? AppPalette.brand)
            )
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var remaining: Decimal { row.progress.effectiveLimit - row.progress.spent }

    /// „651 € von 500 €“; läuft die Hochrechnung über das Limit, steht
    /// stattdessen die Warnung da.
    private var meta: String {
        let usage = String(localized: "\(money(row.progress.spent)) von \(money(row.progress.effectiveLimit))")
        if row.progress.isOverBudget { return usage }
        if let projection = row.projection, projection > row.progress.effectiveLimit {
            return String(localized: "bei diesem Tempo ≈ \(money(projection - row.progress.effectiveLimit)) drüber")
        }
        return usage
    }

    private var accessibilityText: String {
        let amount = PrivacyAwareMoney.accessibilityLabel(abs(remaining), currency: row.currency, privacy: privacyState)
        let state = remaining < 0 ? String(localized: "\(amount) drüber") : String(localized: "\(amount) übrig")
        return "\(row.name), \(state), \(meta)"
    }

    private func money(_ value: Decimal) -> String {
        PrivacyAwareMoney.wholeString(value, currency: row.currency, privacy: privacyState)
    }
}
#endif

#if DEBUG
#Preview("Budgets") {
    NavigationStack {
        BudgetsView(dependencies: PreviewDependencies.dependencies())
    }
    .environment(PrivacyPresentationState())
}
#endif
