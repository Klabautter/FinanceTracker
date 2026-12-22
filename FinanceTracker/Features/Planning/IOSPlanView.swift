#if os(iOS)
import SwiftUI

/// Plan des laufenden Zeitraums. Die Zahl oben teilt ihre Daten mit der
/// Übersicht. Lassen sie sich nicht laden, bleibt die Budgetsumme als eigener,
/// klar benannter Wert.
struct IOSPlanView: View {
    let dependencies: AppDependencies
    // Beim Rückblick in der Übersicht benötigt der Plan weiterhin den laufenden Monat.
    private let overview: DashboardModel
    @State private var currentMonth: DashboardModel?
    @Environment(\.isWorkspaceActive) private var isActive
    private var dashboard: DashboardModel {
        overview.isShowingCurrentMonth ? overview : currentMonth ?? overview
    }

    @State private var budgets: BudgetsModel
    @State private var recurring: FixkostenModel
    @State private var pockets: PocketsModel
    @State private var activeSheet: PlanSheet?
    @State private var today = Calendar.current.startOfDay(for: Date())
    @State private var budgetPendingDeletion: Budget?
    @Environment(PrivacyPresentationState.self) private var privacyState

    private static let pocketLimit = 4

    private enum PlanSheet: Identifiable {
        case addBudget, addRecurring, calculation, amount, settled
        case payment(FixkostenPresentation.MobileItem)
        case suggestions
        case editBudget(Budget)

        var id: String {
            switch self {
            case .calculation: "calculation"
            case .amount: "amount"
            case .settled: "settled"
            case .payment(let item): "payment-\(item.id)"
            case .addBudget: "add-budget"
            case .addRecurring: "add-recurring"
            case .suggestions: "suggestions"
            case .editBudget(let budget): "edit-\(budget.id.uuidString)"
            }
        }
    }

    /// Anlässe, bei denen die Zahl oben veraltet sein kann.
    private struct PlanRefresh: Equatable {
        let isActive: Bool
        let showsCurrentMonth: Bool
        let day: Date
    }

    private enum Route: Hashable {
        case budget(UUID)
        case recurring
        /// Alle Sammlungen; mit ID öffnet sich gleich diese.
        case pockets(UUID?)
    }

    init(dependencies: AppDependencies, dashboard: DashboardModel) {
        self.dependencies = dependencies
        self.overview = dashboard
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
                            Label("Zahlungsplan", systemImage: "calendar.badge.plus")
                        }
                    } label: {
                        Label("Hinzufügen", systemImage: "plus")
                    }
                    .accessibilityIdentifier("plan-add")
                }
            }
            .reloadWhenVisible(revision: budgets.dataRevision) { await loadAll() }
            .task(id: PlanRefresh(isActive: isActive, showsCurrentMonth: overview.isShowingCurrentMonth, day: today)) {
                guard isActive else { return }
                if !overview.isShowingCurrentMonth, currentMonth == nil {
                    currentMonth = DashboardModel(dependencies: dependencies)
                }
                // Lädt nur bei neuem Datenstand oder neuem Kalendertag.
                await dashboard.refreshPlanIfNeeded()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
            ) { _ in
                today = Calendar.current.startOfDay(for: Date())
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .calculation:
                    ForecastDetailsSheet(model: dashboard, snapshot: dashboard.snapshot)
                case .amount:
                    SpendingPlanAmountSheet(model: dashboard)
                case .settled:
                    PlanSettledSheet(model: recurring, dependencies: dependencies)
                case .payment(let item):
                    FixkostenDetailSheet(
                        commitment: item.row.commitment,
                        nextDueDate: item.date,
                        dependencies: dependencies,
                        onChanged: { Task { await recurring.load() } }
                    )
                case .addBudget:
                    AddBudgetSheet(dependencies: dependencies) { Task { await budgets.load() } }
                case .addRecurring:
                    FixkostenCreateSheet(dependencies: dependencies) { Task { await recurring.load() } }
                case .suggestions:
                    RecurringSuggestionReviewSheet(model: recurring)
                case .editBudget(let budget):
                    AddBudgetSheet(dependencies: dependencies, editing: budget) { Task { await budgets.load() } }
                }
            }
            .deletionDialog(
                "Budget löschen?",
                pending: $budgetPendingDeletion,
                message: { budget in
                    budget.isSalaryCycle
                        ? Text("Das Limit pro Gehaltszyklus für diese Kategorie wird entfernt.")
                        : Text("Das monatliche Limit für diese Kategorie wird entfernt.")
                },
                onDelete: { budget in
                    Task { await budgets.delete(budget) }
                }
            )
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .budget(let id):
                    if let progress = budgets.progresses.first(where: { $0.id == id }) {
                        BudgetDetailSheet(progress: progress, dependencies: dependencies) {
                            activeSheet = .editBudget(progress.budget)
                        }
                        // Unterseite: kleiner zentrierter Titel. Der große der
                        // Tab-Wurzel fällt neben Zurück-Knopf und „Bearbeiten“ weg.
                        .environment(\.prefersProminentNavigationTitle, false)
                    } else {
                        // Während der Ansicht gelöscht, z. B. über iCloud.
                        EmptyStateView(
                            title: String(localized: "Budget nicht mehr vorhanden"),
                            message: "",
                            systemImage: "chart.bar"
                        )
                        .background(AppPalette.plainCanvas.ignoresSafeArea())
                    }
                case .recurring:
                    FixkostenView(dependencies: dependencies)
                        .background(AppPalette.plainCanvas.ignoresSafeArea())
                case .pockets(let collectionID):
                    PocketsView(dependencies: dependencies, openCollectionID: collectionID)
                        .background(AppPalette.plainCanvas.ignoresSafeArea())
                }
            }
    }

    private func loadAll() async {
        async let planLoad: Void = dashboard.refreshPlanIfNeeded()
        async let budgetLoad: Void = budgets.load()
        async let recurringLoad: Void = recurring.load()
        async let pocketLoad: Void = pockets.load()
        _ = await (planLoad, budgetLoad, recurringLoad, pocketLoad)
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
                    if let plan = currentPlan {
                        hero(plan)
                            .padding(.top, AppSpacing.s)
                            .padding(.bottom, AppSpacing.l)
                    } else if !dashboard.isLoading, dashboard.hasLoaded, !budgets.progresses.isEmpty {
                        BudgetsHeadline(model: budgets)
                            .padding(.top, AppSpacing.s)
                            .padding(.bottom, AppSpacing.l)
                    }
                    recurringSection
                    budgetSection.padding(.top, AppSpacing.l)
                    pocketSection.padding(.top, AppSpacing.l)
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.bottom, AppSpacing.xl)
            }
            .syncRefreshable { await loadAll() }
            .background(AppPalette.plainCanvas)
        }
    }

    // MARK: - Noch frei

    private var currentPlan: SpendingPlan? {
        dashboard.isShowingCurrentMonth ? dashboard.plan : nil
    }

    private func hero(_ plan: SpendingPlan) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            Button {
                activeSheet = .calculation
            } label: {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    Text(SpendingPlanPresentation.caption(plan))
                        .font(.body)
                        .foregroundStyle(.secondary)
                    PlainAdaptiveRow {
                        HStack(spacing: AppSpacing.s) {
                            let value = SpendingPlanPresentation.headline(plan)
                            HeroAmountText(
                                value: value,
                                currency: dashboard.currency,
                                showsFraction: value < 1 && value != 0,
                                displaySize: 52, currencySize: 28
                            )
                            .accessibilityIdentifier("dashboard-available-amount")
                            Image(systemName: "info.circle")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    } trailing: {
                        if let perDay = SpendingPlanPresentation.perDay(plan, currency: dashboard.currency, privacy: privacyState) {
                            Text(perDay)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Zeigt, wie gerechnet wird.")
            .accessibilityIdentifier("home-forecast-info")
            SpendingPlanUsage(plan: plan, currency: dashboard.currency) { activeSheet = .amount }
                .font(.subheadline)
            if let excluded = SpendingPlanPresentation.excluded(plan) {
                Text(excluded).font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
            }
        }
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
            LoadingIndicator()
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
            PlainSectionHeader(String(localized: "Budgets")).frame(minHeight: 40)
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
                let rows = BudgetOverviewPresentation.attentionOrder(budgets.progresses.map { BudgetOverviewRow($0) })
                ForEach(rows) { row in
                    NavigationLink(value: Route.budget(row.id)) {
                        BudgetPlanRow(row: row, category: budgets.leadCategory(for: row.progress), compact: true)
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
                    NavigationLink(value: Route.recurring) {
                        Text("Alle").frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Alle wiederkehrenden Zahlungen anzeigen")
                    .accessibilityIdentifier("plan-recurring-all")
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
                        PlainLinkLabel(title: String(localized: "Ersten Zahlungsplan anlegen"))
                    }
                    .buttonStyle(.plain)
                }
            } else if !recurring.commitments.isEmpty {
                let schedule = PlanRecurringPresentation(model: recurring)
                monthlyStatus(schedule)
                if schedule.upcoming.isEmpty {
                    Text("In den nächsten 30 Tagen steht nichts an.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, AppSpacing.xs)
                } else {
                    ForEach(schedule.upcoming) { section in
                        Text(section.title())
                            .font(AppTypography.sectionSubtitle.weight(.semibold))
                            .foregroundStyle(section.isOverdue ? AppPalette.critical : .secondary)
                            .padding(.top, AppSpacing.xs)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.items) { item in
                            Button {
                                activeSheet = .payment(item)
                            } label: {
                                RecurringPlanRow(
                                    item: item,
                                    group: section.isOverdue ? .overdue : .later,
                                    category: recurring.category(for: item.row.commitment),
                                    showsDate: section.isOverdue
                                )
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("plan-payment-\(item.id.uuidString)")
                        }
                    }
                }
            }
            if !recurring.suggestions.isEmpty {
                if !recurring.commitments.isEmpty { Divider() }
                suggestionBlock
            }
        }
    }

    private func monthlyStatus(_ schedule: PlanRecurringPresentation) -> some View {
        let month = Date.now.formatted(.dateTime.month(.wide))
        let status: String
        if schedule.dueCount == 0 {
            status = String(localized: "\(month): nichts fällig")
        } else if recurring.openTotal > 0 {
            status = String(localized: "\(month) · \(money(recurring.openTotal, currency: recurring.currency)) offen")
        } else {
            // Z. B. ein noch ausstehender Eingang oder eine Fremdwährung.
            status = month
        }
        return PlainAdaptiveRow {
            Text(status)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("plan-month-status")
        } trailing: {
            if schedule.paidCount > 0 {
                Button {
                    activeSheet = .settled
                } label: {
                    HStack(spacing: AppSpacing.xs) {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(AppPalette.positive)
                        if schedule.paidCount == schedule.dueCount {
                            if schedule.paidCount == 1 { Text("1 erledigt") }
                            else { Text("Alle \(schedule.paidCount) erledigt") }
                        } else {
                            Text("\(schedule.paidCount) erledigt")
                        }
                        Image(systemName: "chevron.right").font(AppTypography.metadata.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("plan-settled")
                .accessibilityHint("Zeigt die zugehörigen Transaktionen.")
            }
        }
        .font(.subheadline)
    }

    private var suggestionBlock: some View {
        let count = recurring.suggestions.count
        return Button {
            activeSheet = .suggestions
        } label: {
            PlainAdaptiveRow {
                (count == 1 ? Text("Vorschlag") : Text("Vorschläge · \(count)"))
                    .font(.callout.weight(.medium))
            } trailing: {
                Text("Prüfen").font(.subheadline).foregroundStyle(AppPalette.brand)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count == 1 ? String(localized: "1 Vorschlag prüfen") : String(localized: "\(count) Vorschläge prüfen"))
        .accessibilityIdentifier("plan-suggestions")
    }

    // MARK: - Sammlungen

    private var pocketSection: some View {
        let current = pockets.items(status: .active) + pockets.items(status: .upcoming)
        return VStack(alignment: .leading, spacing: AppSpacing.xs) {
            PlainSectionHeader(String(localized: "Sammlungen")) {
                if !pockets.items.isEmpty {
                    NavigationLink(value: Route.pockets(nil)) {
                        Text("Alle").frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Alle Sammlungen anzeigen")
                }
            }
            failureNotice(pockets.loadState) { await pockets.load() }
            if pockets.items.isEmpty {
                emptyHint(
                    pockets.loadState,
                    text: String(localized: "Eine Sammlung bündelt die Transaktionen einer Reise oder eines Projekts und zeigt, was es gekostet hat.")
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

    private func money(_ value: Decimal, currency: CurrencyCode) -> String {
        if value != 0 && abs(value) < 1 {
            return PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState)
        }
        return PrivacyAwareMoney.wholeString(value, currency: currency, privacy: privacyState)
    }
}
#endif
