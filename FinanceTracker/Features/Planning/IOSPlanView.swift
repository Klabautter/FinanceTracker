#if os(iOS)
import SwiftUI

/// Plan-Tab (iPhone): was kommt. Oben, was diesen Monat noch verfügbar ist
/// (Einnahmen minus Verbrauch, offene Fixkosten und Budgetrest; ein Tipp
/// zeigt den Rechenweg), darunter jedes Budget, die wiederkehrenden
/// Zahlungen mit ihren nächsten Terminen und die laufenden Sammlungen.
/// Ohne belastbare Prognose steht oben, was in den Budgets übrig ist.
/// Jeder Abschnitt zeigt seinen eigenen Lade-, Leer- und Fehlerzustand.
struct IOSPlanView: View {
    let dependencies: AppDependencies
    /// Geteilt mit der Übersicht; liefert die Prognose des laufenden Monats.
    let dashboard: DashboardModel

    @State private var budgets: BudgetsModel
    @State private var recurring: FixkostenModel
    @State private var pockets: PocketsModel
    @State private var activeSheet: PlanSheet?
    @State private var budgetPendingDeletion: Budget?
    @Environment(PrivacyPresentationState.self) private var privacyState

    /// So viele Termine und Sammlungen zeigt der Tab, der Rest steht unter „Alle“.
    private static let upcomingLimit = 6
    private static let pocketLimit = 4
    private static let suggestionLimit = 3

    private enum PlanSheet: Identifiable {
        case addBudget, addRecurring, forecast
        /// Vorschläge prüfen; mit ID steht dieser zuerst.
        case suggestions(RecurringSeries.ID?)
        case editBudget(Budget)

        var id: String {
            switch self {
            case .forecast: "forecast"
            case .addBudget: "add-budget"
            case .addRecurring: "add-recurring"
            case .suggestions(let startID): "suggestions-\(startID ?? "")"
            case .editBudget(let budget): "edit-\(budget.id.uuidString)"
            }
        }
    }

    private enum Route: Hashable {
        case budget(UUID)
        /// Alle Wiederkehrenden; mit ID öffnet sich gleich dieser Eintrag.
        case recurring(UUID?)
        /// Alle Sammlungen; mit ID öffnet sich gleich diese.
        case pockets(UUID?)
    }

    init(dependencies: AppDependencies, dashboard: DashboardModel) {
        self.dependencies = dependencies
        self.dashboard = dashboard
        _budgets = State(initialValue: BudgetsModel(dependencies: dependencies))
        _recurring = State(initialValue: FixkostenModel(dependencies: dependencies))
        _pockets = State(initialValue: PocketsModel(dependencies: dependencies))
    }

    var body: some View {
        content
            .navigationTitle("Plan")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            activeSheet = .addBudget
                        } label: {
                            Label("Budget", systemImage: "chart.bar")
                        }
                        Button {
                            activeSheet = .addRecurring
                        } label: {
                            Label("Wiederkehrender Eintrag", systemImage: "calendar.badge.plus")
                        }
                    } label: {
                        Label("Hinzufügen", systemImage: "plus")
                    }
                    .accessibilityIdentifier("plan-add")
                }
            }
            .reloadWhenVisible(revision: budgets.dataRevision) { await loadAll() }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .forecast:
                    ForecastDetailsSheet(model: dashboard, snapshot: dashboard.snapshot)
                case .addBudget:
                    AddBudgetSheet(dependencies: dependencies) { Task { await budgets.load() } }
                case .addRecurring:
                    FixkostenCreateSheet(dependencies: dependencies) { Task { await recurring.load() } }
                case .suggestions(let startID):
                    RecurringSuggestionReviewSheet(model: recurring, startID: startID)
                case .editBudget(let budget):
                    AddBudgetSheet(dependencies: dependencies, editing: budget) { Task { await budgets.load() } }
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
                        Task { await budgets.delete(budget) }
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
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .budget(let id):
                    if let progress = budgets.progresses.first(where: { $0.id == id }) {
                        BudgetDetailSheet(progress: progress, dependencies: dependencies, onEdit: {
                            activeSheet = .editBudget(progress.budget)
                        })
                        // Unterseite: kleiner zentrierter Titel. Der große der
                        // Tab-Wurzel fällt neben Zurück-Knopf und „Bearbeiten“ weg.
                        .environment(\.prefersProminentNavigationTitle, false)
                    }
                case .recurring(let commitmentID):
                    FixkostenView(dependencies: dependencies, openCommitmentID: commitmentID)
                        .background(AppPalette.plainCanvas.ignoresSafeArea())
                case .pockets(let collectionID):
                    PocketsView(dependencies: dependencies, openCollectionID: collectionID)
                        .background(AppPalette.plainCanvas.ignoresSafeArea())
                }
            }
    }

    private func loadAll() async {
        async let budgetLoad: Void = budgets.load()
        async let recurringLoad: Void = recurring.load()
        async let pocketLoad: Void = pockets.load()
        _ = await (budgetLoad, recurringLoad, pocketLoad)
    }

    private var hasContent: Bool {
        !budgets.progresses.isEmpty || !recurring.commitments.isEmpty
            || !recurring.suggestions.isEmpty || !pockets.items.isEmpty
    }

    @ViewBuilder
    private var content: some View {
        let load = LoadState.combined([budgets.loadState, recurring.loadState, pockets.loadState])
        switch ScreenState(load: load, hasContent: hasContent) {
        case .loading:
            LoadingStateView()
        case .failed(let message):
            ErrorStateView(message: message) { Task { await loadAll() } }
        case .empty, .content:
            // Auch leer bleibt die Seite stehen: Jeder Abschnitt erklärt,
            // wozu er da ist, und bietet das Anlegen an.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let forecast = availableForecast {
                        availableHero(forecast)
                            .padding(.top, AppSpacing.s)
                            .padding(.bottom, AppSpacing.xl)
                    } else if !budgets.progresses.isEmpty {
                        BudgetsHeadline(model: budgets)
                            .padding(.top, AppSpacing.s)
                            .padding(.bottom, AppSpacing.xl)
                    }
                    budgetSection
                    recurringSection
                        .padding(.top, AppSpacing.xxl)
                    pocketSection
                        .padding(.top, AppSpacing.xxl)
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.bottom, AppSpacing.xl)
            }
            .syncRefreshable { await loadAll() }
            .background(AppPalette.plainCanvas)
        }
    }

    // MARK: - Noch verfügbar

    /// Prognose des laufenden Monats, wenn die Datenbasis dafür reicht.
    private var availableForecast: ForecastSnapshot? {
        guard dashboard.isShowingCurrentMonth, let forecast = dashboard.forecast, forecast.confidence != .low else { return nil }
        return forecast
    }

    /// Die eine Zahl des Plan-Tabs; ein Tipp zeigt, wie sie entsteht.
    private func availableHero(_ forecast: ForecastSnapshot) -> some View {
        Button {
            activeSheet = .forecast
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Noch verfügbar")
                    .font(.body)
                    .foregroundStyle(.secondary)
                HeroAmountText(value: forecast.availableAmount, currency: dashboard.currency)
                    .accessibilityIdentifier("dashboard-available-amount")
                HStack(spacing: 4) {
                    Text(availableSubline(forecast))
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Zeigt, wie gerechnet wird.")
        .accessibilityIdentifier("home-forecast-info")
    }

    /// „bis 31. Dez. · ≈ 41 € pro Tag“.
    private func availableSubline(_ forecast: ForecastSnapshot) -> String {
        guard let interval = dashboard.dashboardInterval else { return "" }
        let lastDay = Calendar.current.date(byAdding: .second, value: -1, to: interval.end) ?? interval.end
        let until = String(localized: "bis \(lastDay.formatted(.dateTime.day().month(.abbreviated)))")
        guard forecast.availableAmount > 0, forecast.daysRemaining >= 3 else { return until }
        let perDay = PrivacyAwareMoney.wholeString(forecast.availablePerDay, currency: dashboard.currency, privacy: privacyState)
        return String(localized: "\(until) · ≈ \(perDay) pro Tag")
    }

    // MARK: - Abschnittszustände

    /// Schlug das Laden eines Abschnitts fehl, steht das am Abschnitt, auch
    /// wenn die anderen Abschnitte Inhalt haben.
    @ViewBuilder
    private func failureNotice(_ state: LoadState, retry: @escaping @MainActor () async -> Void) -> some View {
        if let message = state.failureMessage {
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                InlineNotice(message: message, title: String(localized: "Konnte nicht geladen werden"), tone: .warning)
                Button("Erneut versuchen") { Task { await retry() } }
                    .font(.body.weight(.medium))
            }
            .padding(.vertical, AppSpacing.xs)
        }
    }

    /// Leerer Abschnitt: Spinner, solange noch geladen wird; die Erklärung
    /// mit Aktion erst, wenn feststeht, dass es nichts gibt. Nach einem
    /// Fehler steht nur der Fehlerhinweis da, kein „Lege etwas an“.
    @ViewBuilder
    private func emptyHint<Action: View>(
        _ state: LoadState,
        text: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        switch state {
        case .idle, .loading:
            ProgressView()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, AppSpacing.s)
        case .loaded:
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                Text(text)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                action()
            }
            .padding(.vertical, AppSpacing.xs)
        case .failed:
            EmptyView()
        }
    }

    // MARK: - Budgets

    private var budgetSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            PlainSectionHeader(String(localized: "Budgets"))
            failureNotice(budgets.loadState) { await budgets.load() }
            if let actionError = budgets.actionError {
                InlineNotice(message: actionError, tone: .critical, onDismiss: { budgets.dismissActionError() })
            }
            if budgets.progresses.isEmpty {
                emptyHint(
                    budgets.loadState,
                    text: String(localized: "Ein Budget setzt einer Kategorie ein Monatslimit und zeigt, wie viel davon noch übrig ist.")
                ) {
                    Button {
                        activeSheet = .addBudget
                    } label: {
                        PlainLinkLabel(title: String(localized: "Erstes Budget anlegen"))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                if availableForecast != nil {
                    // Steht oben die Prognose, genügt hier eine Zeile zur Summe.
                    Text("\(money(budgets.totalSpent)) von \(money(budgets.totalLimit)) ausgegeben")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                let rows = BudgetOverviewPresentation.attentionOrder(budgets.progresses.map { BudgetOverviewRow($0) })
                ForEach(rows) { row in
                    NavigationLink(value: Route.budget(row.id)) {
                        BudgetPlanRow(row: row, category: budgets.primaryCategory(for: row.progress))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("budget-row-\(row.name)")
                    .contextMenu {
                        Button {
                            activeSheet = .editBudget(row.progress.budget)
                        } label: {
                            Label("Bearbeiten", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            budgetPendingDeletion = row.progress.budget
                        } label: {
                            Label("Löschen", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Wiederkehrend

    private var recurringSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            PlainSectionHeader(String(localized: "Wiederkehrend")) {
                // Auch mit nur ignorierten Vorschlägen: Dort holt man sie zurück.
                if !recurring.commitments.isEmpty || !recurring.suggestions.isEmpty || !recurring.hiddenSuggestions.isEmpty {
                    NavigationLink(String(localized: "Alle"), value: Route.recurring(nil))
                }
            }
            failureNotice(recurring.loadState) { await recurring.load() }
            if let actionError = recurring.actionError {
                InlineNotice(message: actionError, tone: .critical, onDismiss: { recurring.dismissActionError() })
            }
            if recurring.commitments.isEmpty, recurring.suggestions.isEmpty {
                emptyHint(
                    recurring.loadState,
                    text: String(localized: "Trage Miete, Abos und Gehalt ein. Regelmäßige Ausgaben erkennt die App auch selbst und schlägt sie hier vor.")
                ) {
                    Button {
                        activeSheet = .addRecurring
                    } label: {
                        PlainLinkLabel(title: String(localized: "Ersten Eintrag anlegen"))
                    }
                    .buttonStyle(.plain)
                }
            } else if !recurring.commitments.isEmpty {
                Text(monthStatus)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                let upcoming = upcomingItems
                if upcoming.isEmpty {
                    Text("In den nächsten 30 Tagen steht nichts an.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, AppSpacing.xs)
                } else {
                    ForEach(upcoming, id: \.item.id) { entry in
                        NavigationLink(value: Route.recurring(entry.item.id)) {
                            RecurringPlanRow(
                                item: entry.item,
                                group: entry.group,
                                category: recurring.category(for: entry.item.row.commitment)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            suggestionBlock
        }
    }

    /// Was die App selbst erkannt hat: die ersten Vorschläge als Zeilen, ein
    /// Tipp öffnet das Prüfen. Übernommen wird nichts ohne Bestätigung.
    @ViewBuilder
    private var suggestionBlock: some View {
        let suggestions = recurring.suggestions
        if !suggestions.isEmpty {
            Text("Automatisch erkannt")
                .font(.subheadline.weight(.semibold))
                .padding(.top, AppSpacing.m)
                .accessibilityAddTraits(.isHeader)
            ForEach(suggestions.prefix(Self.suggestionLimit)) { series in
                Button {
                    activeSheet = .suggestions(series.id)
                } label: {
                    RecurringSuggestionRow(series: series, category: recurring.category(for: series))
                }
                .buttonStyle(.plain)
                .accessibilityHint("Öffnet den Vorschlag zum Übernehmen oder Ignorieren")
                .accessibilityIdentifier("plan-suggestion-row")
            }
            Button {
                activeSheet = .suggestions(nil)
            } label: {
                PlainLinkLabel(title: suggestions.count == 1
                    ? String(localized: "1 Vorschlag prüfen")
                    : String(localized: "\(suggestions.count) Vorschläge prüfen"))
            }
            .buttonStyle(.plain)
            .padding(.top, AppSpacing.xs)
            .accessibilityIdentifier("plan-suggestions")
        }
    }

    /// Nur, was ansteht (überfällig, diese Woche, später); Erledigtes und
    /// Pausiertes steht unter „Alle“.
    private var upcomingItems: [(group: FixkostenPresentation.MobileGroup, item: FixkostenPresentation.MobileItem)] {
        let rows = recurring.commitments.map { commitment in
            FixkostenOverviewRow(
                commitment: commitment,
                resolution: recurring.currentPeriodResolutions[commitment.id],
                nextDate: recurring.nextExpectedDates[commitment.id] ?? commitment.nextExpectedDate
            )
        }
        return FixkostenPresentation.mobileGroups(rows: rows, upcoming: recurring.upcomingWithin30Days)
            .filter { [.overdue, .thisWeek, .later].contains($0.group) }
            .flatMap { group in group.items.map { (group.group, $0) } }
            .prefix(Self.upcomingLimit)
            .map { $0 }
    }

    /// „Dezember: 0 von 2 erledigt · 985 € offen“. Der Monat steht dabei,
    /// damit „erledigt“ nicht neben einem Termin des nächsten Monats
    /// missverstanden wird.
    private var monthStatus: String {
        let month = Date().formatted(.dateTime.month(.wide))
        let progress = recurring.monthProgress
        guard progress.due > 0 else { return String(localized: "\(month): nichts fällig") }
        let done = String(localized: "\(month): \(progress.paid) von \(progress.due) erledigt")
        guard recurring.openTotal > 0 else { return done }
        return String(localized: "\(done) · \(money(recurring.openTotal)) offen")
    }

    // MARK: - Sammlungen

    private var pocketSection: some View {
        let current = pockets.items(status: .active) + pockets.items(status: .upcoming)
        return VStack(alignment: .leading, spacing: AppSpacing.xs) {
            PlainSectionHeader(String(localized: "Sammlungen")) {
                if !pockets.items.isEmpty {
                    NavigationLink(String(localized: "Alle"), value: Route.pockets(nil))
                }
            }
            failureNotice(pockets.loadState) { await pockets.load() }
            if pockets.items.isEmpty {
                emptyHint(
                    pockets.loadState,
                    text: String(localized: "Eine Sammlung bündelt die Buchungen einer Reise oder eines Projekts und zeigt, was es gekostet hat.")
                ) {
                    NavigationLink(value: Route.pockets(nil)) {
                        PlainLinkLabel(title: String(localized: "Erste Sammlung anlegen"))
                    }
                    .buttonStyle(.plain)
                }
            } else if current.isEmpty {
                let finished = pockets.items(status: .completed).count
                Text(finished == 1
                     ? String(localized: "Gerade läuft keine Sammlung, 1 ist abgeschlossen.")
                     : String(localized: "Gerade läuft keine Sammlung, \(finished) sind abgeschlossen."))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, AppSpacing.xs)
            } else {
                ForEach(current.prefix(Self.pocketLimit)) { item in
                    NavigationLink(value: Route.pockets(item.id)) {
                        PocketPlanRow(item: item)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func money(_ value: Decimal) -> String {
        PrivacyAwareMoney.wholeString(value, currency: recurring.currency, privacy: privacyState)
    }
}
#endif
