import SwiftUI
import Charts

/// Eingebettetes Budget-Detail für Navigation und macOS-Inspector.
struct BudgetDetailSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBudgetRepository & HasCategoryRepository & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    let progress: BudgetProgress
    let dependencies: Dependencies
    let onEdit: () -> Void

    @State private var model: BudgetDetailModel
    @Environment(PrivacyPresentationState.self) private var privacyState

    init(
        progress: BudgetProgress, dependencies: Dependencies, onEdit: @escaping () -> Void
    ) {
        self.progress = progress
        self.dependencies = dependencies
        self.onEdit = onEdit
        _model = State(initialValue: BudgetDetailModel(dependencies: dependencies))
    }

    private var leadCategory: Category? {
        progress.budget.leadCategory(in: Dictionary(uniqueKeysWithValues: model.categories.map { ($0.id, $0) }))
    }

    var body: some View {
        Form {
            #if os(iOS)
            // iPhone: derselbe Kopf wie im Plan-Tab – eine leise Zeile, die
            // große neutrale Zahl, der Balken, darunter Verbrauch und Limit.
            Section {
                let remaining = progress.effectiveLimit - progress.spent
                let period = BudgetOverviewPresentation.periodRange(progress.period)
                VStack(alignment: .leading, spacing: 4) {
                    Text(remaining < 0 ? String(localized: "Überschritten · \(period)") : String(localized: "Noch übrig · \(period)"))
                        .font(.body)
                        .foregroundStyle(.secondary)
                    HeroAmountText(value: abs(remaining), currency: progress.currency)
                    BudgetProgressBar(
                        progress: progress,
                        category: leadCategory,
                        height: 8,
                        marker: BudgetOverviewPresentation.expectedFraction(for: progress)
                    )
                    .padding(.top, AppSpacing.s)
                    .padding(.bottom, AppSpacing.xs)
                    .accessibilityLabel("Vom Budget ausgegeben")
                    Text(BudgetOverviewPresentation.usageLabel(spent: progress.spent, limit: progress.effectiveLimit) {
                        PrivacyAwareMoney.decimalString($0, currency: progress.currency, privacy: privacyState)
                    })
                        .font(.body)
                        .foregroundStyle(.secondary)
                    if model.fxSnapshot != nil || model.fxIsLoading {
                        FXRateStatusView(snapshot: model.fxSnapshot, isLoading: model.fxIsLoading)
                    }
                }
                .padding(.vertical, 4)
                .listRowSeparator(.hidden)
            }
            .untitledSection()
            #else
            Section {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                        HStack(spacing: AppSpacing.m) {
                            IconTile(systemName: progress.budget.systemIconName, color: CategoryColorToken.budgetColor(category: leadCategory), size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(progress.budget.name)
                                    .font(.headline)
                                Text(BudgetOverviewPresentation.periodRange(progress.period))
                                    .font(AppTypography.metadata)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(PrivacyAwareMoney.decimalString(abs(progress.spent), currency: progress.currency, privacy: privacyState))
                                .font(AppTypography.largeMetric.monospacedDigit())
                            (progress.spent < 0
                                ? Text("Netto gutgeschrieben")
                                : Text("von \(PrivacyAwareMoney.decimalString(progress.effectiveLimit, currency: progress.currency, privacy: privacyState))"))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        (progress.isOverBudget
                             ? Text("\(PrivacyAwareMoney.decimalString(BudgetOverviewPresentation.variance(for: progress), currency: progress.currency, privacy: privacyState)) drüber")
                             : Text("\(PrivacyAwareMoney.decimalString(progress.remaining, currency: progress.currency, privacy: privacyState)) übrig"))
                            .font(AppTypography.metadata)
                            .foregroundStyle(progress.isOverBudget ? AppPalette.critical : .secondary)
                        BudgetProgressBar(progress: progress, category: leadCategory, height: 8)
                            .accessibilityLabel("Vom Budget ausgegeben")
                        if model.fxSnapshot != nil || model.fxIsLoading {
                            FXRateStatusView(snapshot: model.fxSnapshot, isLoading: model.fxIsLoading)
                        }
                    #if os(macOS)
                    Button("Bearbeiten", action: onEdit)
                        .secondaryActionStyle()
                        .keyboardShortcut(.return, modifiers: [.command])
                        .accessibilityLabel("Budget \(progress.budget.name) bearbeiten")
                    #endif
                }
                .padding(.vertical, 4)
            }
            .untitledSection()

            #endif

            Section(Self.categorySectionTitle) {
                    LabeledContent(
                        "Periodentyp",
                        value: BudgetOverviewPresentation.periodType(for: progress.budget)
                    )
                    // iPhone: Der Zeitraum steht schon über der großen Zahl.
                    #if os(macOS)
                    LabeledContent(
                        "Zeitraum",
                        value: BudgetOverviewPresentation.periodRange(progress.period)
                    )
                    #endif
                    if model.isLoading {
                        Text("Kategorien werden geladen …")
                            .foregroundStyle(.secondary)
                    } else if model.categories.isEmpty {
                        (progress.budget.categoryIDs.isEmpty && progress.budget.isSalaryCycle
                             ? Text("Alle Ausgabenkategorien")
                             : Text("Keine Kategorien zugeordnet"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.categories) { category in
                            HStack(spacing: AppSpacing.s) {
                                #if os(iOS)
                                CategoryDot(category: category)
                                #else
                                IconTile(systemName: category.systemIconName, color: category.colorToken.color, size: 22)
                                #endif
                                Text(category.name)
                            }
                        }
                    }
            }

            if progress.budget.rolloverPolicy == .accumulate {
                Section {
                        Label("Rücklagen-Budget: Nicht ausgegebene Beträge werden übertragen.", systemImage: "arrow.triangle.2.circlepath")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                }
                .untitledSection()
            }

            if let goal = savingsGoal {
                Section("Sparziel") {
                    HStack {
                        LabeledMetric(
                            label: String(localized: "Gespart"),
                            value: PrivacyAwareMoney.decimalString(goal.saved, currency: goal.currency, privacy: privacyState),
                            valueColor: goal.isReached ? AppPalette.positive : .primary
                        )
                        Spacer()
                        LabeledMetric(
                            label: String(localized: "Ziel"),
                            value: PrivacyAwareMoney.decimalString(goal.target, currency: goal.currency, privacy: privacyState)
                        )
                    }
                    FinanceProgressBar(fraction: goal.fraction, height: 8, fillColor: goal.isReached ? AppPalette.positive : AppPalette.spent)
                        .accessibilityLabel("Sparziel \(Int(goal.fraction * 100)) Prozent erreicht")
                    if let targetDate = goal.targetDate {
                        LabeledContent("Zieldatum", value: AppDateFormatter.day(targetDate))
                    }
                    if let requiredMonthly = goal.requiredMonthly {
                        LabeledContent(
                            "Benötigt / Monat",
                            value: PrivacyAwareMoney.decimalString(requiredMonthly, currency: goal.currency, privacy: privacyState)
                        )
                    }
                    (goal.isReached
                        ? Text("Ziel erreicht.")
                        : Text("\(PrivacyAwareMoney.decimalString(goal.shortfall, currency: goal.currency, privacy: privacyState)) fehlen noch."))
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
            }

                // Roadmap #101: Lineare Prognose für das tatsächliche
                // Periodenende (Kalendermonat oder Gehaltszyklus).
            if let projection = periodEndProjection {
                Section("Prognose") {
                        HStack {
                            LabeledMetric(
                                label: String(localized: "Prognose Periodenende"),
                                value: PrivacyAwareMoney.decimalString(projection, currency: progress.currency, privacy: privacyState),
                                valueColor: projection > progress.effectiveLimit ? AppPalette.warning : .primary
                            )
                            Spacer()
                        }
                }
            }

            if !model.isLoading, !model.amountHistory.isEmpty {
                Section("Verlauf") {
                        ForEach(sortedHistory) { entry in
                            LabeledContent(
                                AppDateFormatter.monthYear(entry.periodStart),
                                value: PrivacyAwareMoney.decimalString(entry.amount, currency: entry.currency, privacy: privacyState)
                            )
                        }
                }
            }

            if !model.isLoading, model.loadErrorMessage == nil, !model.contributions.isEmpty, showsTrend {
                Section("Trend") {
                        cumulativeTrend
                            .frame(height: 120)
                }
            }

            Section("Beiträge dieser Periode") {
                    if model.isLoading {
                        Text("Beiträge werden geladen …")
                            .foregroundStyle(.secondary)
                    } else if let loadErrorMessage = model.loadErrorMessage {
                        Label(loadErrorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppPalette.critical)
                        Button("Erneut laden") {
                            Task { await model.load(progress: progress) }
                        }
                    } else if model.contributions.isEmpty {
                        Text("Keine Beiträge gefunden.")
                            .foregroundStyle(.secondary)
                    } else {
                        // WP9: Die Liste zeigt exakt die Contributions der
                        // gemeinsamen Pipeline (Header == Summe der Liste).
                        ForEach(model.contributions.prefix(50)) { contribution in
                            HStack {
                                #if os(iOS)
                                InitialMark(
                                    name: contribution.merchantName,
                                    color: model.categories.first { $0.id == contribution.categoryID }?.colorToken.color
                                )
                                #else
                                CategoryAvatar(category: model.categories.first { $0.id == contribution.categoryID }, size: 24)
                                #endif
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(contribution.isSplitLine ? (contribution.note ?? String(localized: "Split-Position")) : contribution.merchantName)
                                        .lineLimit(1)
                                    HStack(spacing: AppSpacing.xs) {
                                        Text(AppDateFormatter.day(contribution.date))
                                        // Umgerechnete Beträge
                                        // niemals wie native ausweisen.
                                        if let origin = contribution.convertedFrom {
                                            Text("· \(origin.rawValue) zum Referenzkurs")
                                        }
                                    }
                                    .font(AppTypography.metadata)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(PrivacyAwareMoney.decimalString(contribution.amount, currency: progress.currency, privacy: privacyState))
                                    .font(.callout.monospacedDigit())
                            }
                        }
                        if model.contributions.count > 50 {
                            Label(
                                "50 von \(model.contributions.count) Beiträgen angezeigt. Die Budgetsumme berücksichtigt alle Beiträge.",
                                systemImage: "info.circle"
                            )
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .financeFormStyle()
        .loadingLine(while: model.isLoading)
        .workspaceNavigationTitle(progress.budget.name)
        #if os(iOS)
        // Wie alle Detailseiten auf dem iPhone: „Bearbeiten“ oben rechts.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Bearbeiten", action: onEdit)
                    .accessibilityLabel("Budget \(progress.budget.name) bearbeiten")
            }
        }
        #endif
        .accessibilityIdentifier("budget-detail-\(progress.budget.name)")
        .task(id: progress) { await model.load(progress: progress) }
    }

    /// WP6 (§46-48): Das Detail verwendet EXAKT die Periode aus dem
    /// BudgetProgress: dieselbe Auflösung wie die Übersicht, kein
    /// eigener Resolver-Aufruf (Overview == Detail per Konstruktion).
    private var currentPeriodInterval: DateInterval {
        progress.period
    }

    private var periodEndProjection: Decimal? {
        BudgetOverviewPresentation.projection(for: progress)
    }

    /// P2 Sparziel-Fortschritt aus dem Budget-Progress (gleiche Währung,
    /// keine Conversion). Nil = kein Sparziel gesetzt.
    private var savingsGoal: SavingsGoalProgress? {
        SavingsGoalCalculator().goalProgress(for: progress)
    }

    private static var categorySectionTitle: String {
        #if os(iOS)
        String(localized: "Kategorien")
        #else
        String(localized: "Zeitraum & Kategorien")
        #endif
    }

    /// iPhone: Ein einzelner Buchungstag ergibt keine Linie, nur ein leeres
    /// Raster; der Trend erscheint ab zwei Tagen.
    private var showsTrend: Bool {
        #if os(iOS)
        Set(model.contributions.map { Calendar.current.startOfDay(for: $0.date) }).count > 1
        #else
        true
        #endif
    }

    private var sortedHistory: [BudgetAmountHistory] {
        model.amountHistory.sorted { $0.periodStart > $1.periodStart }
    }

    /// WP9: Kumulativer Ausgabenverlauf ausschließlich über die
    /// effektiven Budget-Contributions (nicht über rohe Beträge);
    /// das Trend-Ende ist damit identisch mit dem Header.
    private var cumulativeTrend: some View {
        let dailyTotals = Dictionary(grouping: model.contributions, by: { contribution in
            Calendar.current.startOfDay(for: contribution.date)
        })
        let days = dailyTotals.keys.sorted()
        var cumulative: [(day: Date, amount: Decimal)] = []
        var running: Decimal = 0
        for day in days {
            let daySum = (dailyTotals[day] ?? []).reduce(into: Decimal(0)) { $0 += $1.amount }
            running += daySum
            cumulative.append((day, running))
        }

        let lineColor = CategoryColorToken.budgetBarColor(category: leadCategory, isOverBudget: progress.isOverBudget)
        return Chart {
            ForEach(cumulative, id: \.day) { point in
                AreaMark(
                    x: .value("Datum", point.day, unit: .day),
                    y: .value("Kumuliert", NSDecimalNumber(decimal: point.amount).doubleValue)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(LinearGradient(colors: [lineColor.opacity(0.2), lineColor.opacity(0)], startPoint: .top, endPoint: .bottom))
                LineMark(
                    x: .value("Datum", point.day, unit: .day),
                    y: .value("Kumuliert", NSDecimalNumber(decimal: point.amount).doubleValue)
                )
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .foregroundStyle(lineColor)
            }
            RuleMark(y: .value("Limit", NSDecimalNumber(decimal: progress.effectiveLimit).doubleValue))
                .foregroundStyle(Color.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .annotation(position: .top, alignment: .leading) {
                    Text("Limit")
                        .font(AppTypography.compactMetadata)
                        .foregroundStyle(.secondary)
                }
        }
        #if os(iOS)
        // Ganzer Budgetzeitraum mit Tagen statt Uhrzeiten.
        .chartXScale(domain: progress.period.start...progress.period.end)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
            }
        }
        #endif
        .chartYAxis {
            if !privacyState.hidesAmounts {
                AxisMarks(position: .trailing)
            }
        }
        .chartAccessibilitySummary(
            "Kumulierter Ausgabenverlauf im Monat, aktuell \(PrivacyAwareMoney.accessibilityLabel(running, currency: progress.currency, privacy: privacyState))"
        )
    }
}

/// Lädt Beiträge, Verlauf und Kategorien eines Budgets für das Detail
/// (AGENTS.md Regeln 1 und 37).
@MainActor
@Observable
final class BudgetDetailModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBudgetRepository & HasCategoryRepository & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    private(set) var contributions: [BudgetContribution] = []
    private(set) var amountHistory: [BudgetAmountHistory] = []
    private(set) var categories: [Category] = []
    private(set) var fxSnapshot: FXRateSnapshot?
    private(set) var fxIsLoading = false
    private(set) var loadState: LoadState = .idle
    private let dependencies: Dependencies
    private let effectiveTransactionResolver = EffectiveTransactionResolver()

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Vor dem ersten Laden gilt das Detail ebenfalls als ladend.
    var isLoading: Bool { loadState == .loading || loadState == .idle }
    var loadErrorMessage: String? { loadState.failureMessage }

    func load(progress: BudgetProgress) async {
        loadState = .loading
        fxIsLoading = false
        contributions = []
        amountHistory = []
        categories = []
        fxSnapshot = nil
        defer {
            fxIsLoading = false
        }
        let currentPeriodInterval = progress.period

        do {
            async let historyTask = dependencies.budgetRepository.amountHistory(budgetID: progress.budget.id)
            async let categoriesTask = dependencies.categoryRepository.categories()

            // WP8/WP9: Die Detail-Query nutzt IMMER die Resolver-Periode des
            // Budgets (nicht alle historischen Transactions der Kategorie).
            var query = TransactionQuery()
            query.categoryIDs = progress.budget.categoryIDs
            query.dateInterval = currentPeriodInterval
            async let transactionsTask = dependencies.transactionRepository.transactions(matching: query)
            let (history, allCategories, periodRaw) = try await (historyTask, categoriesTask, transactionsTask)
            amountHistory = history
            categories = allCategories
                .filter { progress.budget.categoryIDs.contains($0.id) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            // WP9: Dieselbe effektive Semantik wie der Budget-Header:
            // Annotationen auflösen, Split-Lines laden, dann die gemeinsame
            // Contribution-Pipeline.
            let annotations = try await dependencies.transactionAnnotationRepository.annotations(
                transactionIDs: Set(periodRaw.map(\.id))
            )
            let effective = effectiveTransactionResolver.applying(annotations: annotations, to: periodRaw)

            // WP11 (§83-84): Split-Lines SCOPED auf die Parent-Transactions
            // der Periode, kein Full-Split-Load. Kein try?: Split-Fehler
            // dürfen keine falsche Budgetzahl zeigen (§85).
            let splitLines = try await dependencies.transactionSplitRepository.splitLines(
                parentTransactionIDs: Set(periodRaw.map(\.id))
            )
            // Fremdwährung nur dann über den FX-Provider umrechnen (#19/#35);
            // reine Basiswährung braucht kein I/O.
            let needsFX = effective.contains { $0.amount.currency != progress.budget.currency }
            let converter: CurrencyConverter
            if needsFX {
                fxIsLoading = true
                let snapshot = await dependencies.fxRateProvider.snapshot()
                fxIsLoading = false
                fxSnapshot = snapshot
                converter = snapshot.converter
            } else {
                fxSnapshot = nil
                converter = CurrencyConverter()
            }
            contributions = BudgetContributionCalculator(converter: converter).contributions(
                budget: progress.budget,
                transactions: effective,
                splitLines: splitLines,
                period: currentPeriodInterval
            )
        } catch {
            // Abgebrochen, weil ein anderes Budget gewählt wurde: das neue
            // Laden setzt den Zustand, hier nichts überschreiben.
            if Task.isCancelled { return }
            // WP11 (§86): Fehler nie als „keine Splits" maskieren; sichtbare
            // Fehlermeldung statt scheinbar präziser Zahl.
            contributions = []
            categories = []
            loadState = .failed(String(localized: "Budgetdaten konnten nicht vollständig geladen werden."))
            return
        }
        if !Task.isCancelled { loadState = .loaded }
    }
}
