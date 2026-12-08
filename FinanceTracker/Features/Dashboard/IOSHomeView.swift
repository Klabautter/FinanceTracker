#if os(iOS)
import Charts
import SwiftUI

/// iPhone-Übersicht zeigt, was war: was im Monat ausgegeben wurde, der
/// Verlauf gegen den Vormonat, wofür (größte Ausgaben) und die letzten
/// Buchungen; dazu Hinweise (ausblendbar) und der Gesamtstand der Konten.
/// Was kommt – verfügbarer Betrag, Budgets, Termine – steht im Plan-Tab.
/// Pro Abschnitt eine Zahl und höchstens eine Zeile dazu.
struct IOSHomeView: View {
    let model: DashboardModel
    let snapshot: AnalyticsSnapshot
    /// Bankabruf-, Import- und Planungshinweise aus dem Host.
    var statusHeader: AnyView?
    var onShowAllTransactions: (() -> Void)?
    let onOpenCategory: (CategoryTotal) -> Void
    let onOpenReviewQueue: () -> Void
    let onOpenTransaction: (Transaction.ID) -> Void
    var onShowBudgets: (() -> Void)?
    var onShowRecurring: (() -> Void)?
    var onShowAccounts: (() -> Void)?
    var bankRefreshStatus: BankRefreshStatus?
    /// Das Ergebnis stand lange genug da und darf verschwinden.
    var onBankRefreshStatusShown: (() -> Void)?

    @Environment(PrivacyPresentationState.self) private var privacyState
    @State private var selectedDay: Int?
    @State private var showsForecastDetails = false
    @State private var showsAllCategories = false

    /// Kategorien, die „Größte Ausgaben“ ohne Aufklappen zeigt.
    private static let collapsedCategoryLimit = 4
    private static let recentLimit = 4

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                    .padding(.top, AppSpacing.l)
                if let bankRefreshStatus {
                    BankRefreshStatusLine(status: bankRefreshStatus)
                        .padding(.top, AppSpacing.s)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if hasConvertedAmounts {
                    CurrencyConversionNotice(
                        snapshot: snapshot,
                        baseCurrency: model.currency,
                        fxSnapshot: model.fxSnapshot,
                        fxIsLoading: model.fxIsLoading
                    )
                    .padding(.top, AppSpacing.m)
                }
                chart
                    .padding(.top, AppSpacing.xl)
                if let statusHeader {
                    statusHeader
                        .padding(.top, AppSpacing.xl)
                }
                noticeSection
                if snapshot.transactionCount == 0 {
                    Text("In diesem Monat gibt es keine Transaktionen.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.top, AppSpacing.xl)
                }
                categorySection
                recentSection
                accountSection
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.bottom, AppSpacing.xl)
        }
        .bankRefreshable { await model.load() }
        .animation(.snappy, value: bankRefreshStatus)
        .task(id: bankRefreshStatus) {
            // Das Ergebnis nur kurz zeigen, dann blendet die Zeile aus.
            guard case .finished = bankRefreshStatus else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            onBankRefreshStatusShown?()
        }
        .background(AppPalette.plainCanvas)
        .sheet(isPresented: $showsForecastDetails) {
            ForecastDetailsSheet(model: model, snapshot: snapshot, includesForecast: false)
        }
    }

    // MARK: - Die eine Zahl

    private var hasConvertedAmounts: Bool {
        snapshot.convertedForeignTransactionCount > 0 || snapshot.excludedForeignTransactionCount > 0
    }

    private var spentTotal: Decimal {
        model.spendingPace?.currentTotal ?? snapshot.totalSpending
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Ausgegeben")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Spacer(minLength: AppSpacing.s)
                if !model.isShowingCurrentMonth {
                    Button("Heute") { Task { await model.showCurrentMonth() } }
                        .font(.subheadline.weight(.semibold))
                        .secondaryActionStyle()
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                }
            }
            heroAmount
            if let subline {
                Text(subline)
                    .font(.body)
                    .foregroundStyle(sublineColor)
                    .padding(.top, 2)
            }
        }
        .contentShape(Rectangle())
        // Wischen wechselt den Monat; Tippen zeigt den Umrechnungshinweis,
        // wenn Fremdwährungen in der Summe stecken.
        .onTapGesture {
            if hasConvertedAmounts { showsForecastDetails = true }
        }
        .gesture(DragGesture(minimumDistance: 30).onEnded(handleMonthSwipe))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(hasConvertedAmounts ? .isButton : [])
        .accessibilityHint(hasConvertedAmounts ? Text("Zeigt, wie umgerechnet wird.") : Text(verbatim: ""))
        .accessibilityAction(named: Text("Vorheriger Monat")) { Task { await model.showPreviousMonth() } }
        .accessibilityAction(named: Text("Nächster Monat")) { Task { await model.showNextMonth() } }
        .accessibilityIdentifier("home-forecast-info")
        .animation(.snappy, value: model.dashboardInterval)
    }

    private var heroAmount: some View {
        HeroAmountText(value: spentTotal, currency: model.currency)
        .accessibilityIdentifier("dashboard-available-amount")
    }

    /// „121 € mehr als im November bis heute“: der Abstand zum Vormonat am
    /// gleichen Tag. Ohne Vormonat oder bei Gleichstand keine Zeile.
    private var subline: String? {
        guard let pace = model.spendingPace, let previous = pace.previousAtSameDay, let previousMonthName else { return nil }
        let difference = pace.currentTotal - previous
        guard difference != 0 else { return nil }
        let text = PrivacyAwareMoney.wholeString(abs(difference), currency: model.currency, privacy: privacyState)
        if model.isShowingCurrentMonth {
            return difference > 0
                ? String(localized: "\(text) mehr als im \(previousMonthName) bis heute")
                : String(localized: "\(text) weniger als im \(previousMonthName) bis heute")
        }
        return difference > 0
            ? String(localized: "\(text) mehr als im \(previousMonthName)")
            : String(localized: "\(text) weniger als im \(previousMonthName)")
    }

    /// Weniger als im Vormonat grün, mehr rot.
    private var sublineColor: Color {
        guard !privacyState.hidesAmounts, let pace = model.spendingPace, let previous = pace.previousAtSameDay else { return .secondary }
        return pace.currentTotal > previous ? AppPalette.critical : AppPalette.positive
    }

    private func handleMonthSwipe(_ value: DragGesture.Value) {
        let horizontal = value.translation.width
        guard abs(horizontal) > 60, abs(horizontal) > abs(value.translation.height) * 1.5 else { return }
        Task {
            if horizontal > 0 {
                await model.showPreviousMonth()
            } else {
                await model.showNextMonth()
            }
        }
    }

    // MARK: - Verlauf gegen den Vormonat

    @ViewBuilder
    private var chart: some View {
        if let pace = model.spendingPace, !pace.current.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                Chart {
                    ForEach(pace.previous) { point in
                        LineMark(
                            x: .value("Tag", point.day),
                            y: .value("Betrag", double(point.cumulative)),
                            series: .value("Reihe", "Vormonat")
                        )
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    }
                    ForEach(pace.current) { point in
                        AreaMark(x: .value("Tag", point.day), y: .value("Betrag", double(point.cumulative)))
                            .foregroundStyle(LinearGradient(
                                colors: [AppPalette.brand.opacity(0.28), AppPalette.brand.opacity(0)],
                                startPoint: .top,
                                endPoint: .bottom
                            ))
                            .interpolationMethod(.monotone)
                        LineMark(
                            x: .value("Tag", point.day),
                            y: .value("Betrag", double(point.cumulative)),
                            series: .value("Reihe", "Dieser Monat")
                        )
                        .foregroundStyle(AppPalette.brand)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    }
                    if let last = pace.current.last, selectedDay == nil {
                        PointMark(x: .value("Tag", last.day), y: .value("Betrag", double(last.cumulative)))
                            .foregroundStyle(AppPalette.brand)
                            .symbolSize(60)
                    }
                    if let day = selectedDay {
                        RuleMark(x: .value("Tag", day))
                            .foregroundStyle(Color.secondary.opacity(0.4))
                            .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                selectionCallout(day: day, pace: pace)
                            }
                    }
                }
                .chartXScale(domain: 1...max(pace.daysInCurrentMonth, pace.previous.count, 2))
                .chartYScale(domain: Self.chartMinimum(pace)...Self.chartMaximum(pace))
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartXSelection(value: $selectedDay)
                .sensoryFeedback(.selection, trigger: selectedDay)
                .frame(height: 112)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Ausgaben im Monatsverlauf im Vergleich zum Vormonat")
                .accessibilityValue(paceAccessibilityValue(pace))
                legend(pace)
            }
        }
    }

    /// Untergrenze der y-Achse: 0, außer Erstattungen drücken den
    /// Nettoverlauf unter null (Ausgaben sind netto nach Erstattungen).
    private static func chartMinimum(_ pace: SpendingPace) -> Double {
        let values = (pace.current + pace.previous).map { NSDecimalNumber(decimal: $0.cumulative).doubleValue }
        return min(values.min() ?? 0, 0)
    }

    /// Obergrenze der y-Achse: höchster Wert beider Monate, mindestens 1.
    private static func chartMaximum(_ pace: SpendingPace) -> Double {
        let values = (pace.current + pace.previous).map { NSDecimalNumber(decimal: $0.cumulative).doubleValue }
        return max(values.max() ?? 1, 1)
    }

    /// „● Dezember   ● November“: nur die Zuordnung der Linien. Die Beträge
    /// stehen in der Zahl darüber und ihrer Vergleichszeile.
    private func legend(_ pace: SpendingPace) -> some View {
        HStack(spacing: AppSpacing.l) {
            legendItem(color: AppPalette.brand, title: currentMonthName ?? "")
            if pace.previousAtSameDay != nil, let previousMonthName {
                legendItem(color: Color.secondary.opacity(0.6), title: previousMonthName)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityHidden(true)
    }

    private func legendItem(color: Color, title: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(verbatim: title)
        }
    }

    private var currentMonthName: String? {
        model.dashboardInterval?.start.formatted(.dateTime.month(.wide))
    }

    private var previousMonthName: String? {
        guard let start = model.dashboardInterval?.start,
              let previous = Calendar.current.date(byAdding: .month, value: -1, to: start) else { return nil }
        return previous.formatted(.dateTime.month(.wide))
    }

    private func selectionCallout(day: Int, pace: SpendingPace) -> some View {
        let current = pace.current.last { $0.day <= day }
        let previous = pace.previous.last { $0.day <= day }
        let date = model.dashboardInterval.flatMap {
            Calendar.current.date(byAdding: .day, value: day - 1, to: $0.start)
        }
        return VStack(alignment: .leading, spacing: 1) {
            if let date {
                Text(date, format: .dateTime.day().month(.abbreviated))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if let current, day <= (pace.current.last?.day ?? 0) {
                Text(amount(current.cumulative))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppPalette.brand)
            }
            if let previous {
                Text("Vormonat \(amount(previous.cumulative))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                .fill(AppPalette.card)
                .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
        )
    }

    private func paceAccessibilityValue(_ pace: SpendingPace) -> String {
        let current = PrivacyAwareMoney.accessibilityLabel(pace.currentTotal, currency: model.currency, privacy: privacyState)
        guard let previousValue = pace.previousAtSameDay else {
            return String(localized: "Bisher \(current)")
        }
        let previous = PrivacyAwareMoney.accessibilityLabel(previousValue, currency: model.currency, privacy: privacyState)
        return String(localized: "Bisher \(current), Vormonat bis zum gleichen Tag \(previous)")
    }

    // MARK: - Hinweise

    /// Was Aufmerksamkeit braucht: bis zu drei ausblendbare Hinweise und der
    /// Weg zur Prüfliste. Hinweise gelten für heute und stehen deshalb nur
    /// beim laufenden Monat.
    @ViewBuilder
    private var noticeSection: some View {
        let highlights = model.isShowingCurrentMonth ? model.homeHighlights : []
        let reviewCount = model.reviewSummary.totalCount
        if !highlights.isEmpty || reviewCount > 0 {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                ForEach(highlights) { highlight in
                    highlightRow(highlight)
                }
                if reviewCount > 0 {
                    reviewLink(count: reviewCount)
                }
            }
            .padding(.top, AppSpacing.xl)
            .animation(.snappy, value: highlights.map(\.id))
        }
    }

    private func reviewLink(count: Int) -> some View {
        Button(action: onOpenReviewQueue) {
            PlainLinkLabel(title: count == 1
                ? String(localized: "1 Transaktion prüfen")
                : String(localized: "\(count) Transaktionen prüfen"))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DashboardView.reviewQueueLabel(for: model.reviewSummary))
        .accessibilityHint("Öffnet die Prüfliste zum Kategorisieren und Bestätigen.")
        .accessibilityIdentifier("dashboard-review-queue")
    }

    /// Ruhige Zeile: Nur das Symbol trägt die Signalfarbe, der Text bleibt
    /// in der normalen Schriftfarbe. Rechts das Kreuz zum Ausblenden.
    private func highlightRow(_ highlight: HomeHighlight) -> some View {
        let content = highlightContent(highlight)
        return HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
            Button {
                content.action?()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                    Image(systemName: content.systemImage)
                        .foregroundStyle(content.color)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(content.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        if let detail = content.detail {
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    if content.action != nil {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(content.action == nil)
            .accessibilityIdentifier("home-alert")
            Button {
                withAnimation(.snappy) { model.dismissHighlight(highlight) }
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 30, height: 30)
                    .padding(7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Hinweis ausblenden: \(content.title)"))
            .accessibilityIdentifier("home-alert-dismiss")
        }
    }

    private struct HighlightContent {
        let systemImage: String
        let color: Color
        let title: String
        var detail: String?
        var action: (() -> Void)?
    }

    private func highlightContent(_ highlight: HomeHighlight) -> HighlightContent {
        switch highlight {
        case .overdue(let occurrence):
            let name = model.commitmentsByID[occurrence.commitmentID]?.name ?? String(localized: "Zahlung")
            return HighlightContent(
                systemImage: "exclamationmark.circle.fill",
                color: AppPalette.critical,
                title: String(localized: "\(name) überfällig seit \(AppDateFormatter.weekdayDay(occurrence.scheduledDate))"),
                action: onShowRecurring
            )
        case .budget(let row):
            return HighlightContent(
                systemImage: row.status == .over ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill",
                color: row.status == .over ? AppPalette.critical : AppPalette.warning,
                title: budgetAlert(row),
                action: onShowBudgets
            )
        case .insight(let insight):
            let transactionID = insight.transactionIDs.first
            return HighlightContent(
                systemImage: "lightbulb.fill",
                color: AppPalette.brand,
                title: insight.title,
                detail: insight.detail,
                action: transactionID.map { id in { onOpenTransaction(id) } }
            )
        }
    }

    private func budgetAlert(_ row: BudgetOverviewRow) -> String {
        let remaining = row.progress.effectiveLimit - row.progress.spent
        if remaining < 0 {
            return String(localized: "\(row.name): \(PrivacyAwareMoney.wholeString(-remaining, currency: row.currency, privacy: privacyState)) über Budget")
        }
        if let projection = row.projection, projection > row.progress.effectiveLimit {
            return String(localized: "\(row.name): bei diesem Tempo ≈ \(PrivacyAwareMoney.wholeString(projection - row.progress.effectiveLimit, currency: row.currency, privacy: privacyState)) drüber")
        }
        return String(localized: "\(row.name): \(row.status.title)")
    }

    // MARK: - Größte Ausgaben

    @ViewBuilder
    private var categorySection: some View {
        if let share = model.homeCategoryShare(limit: showsAllCategories ? nil : Self.collapsedCategoryLimit) {
            let colors = share.top.map { item in
                CategoryColorToken.areaColor(for: item.categoryID.flatMap { model.categoriesByID[$0] })
            }
            let canExpand = showsAllCategories || share.rest > 0
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                PlainSectionHeader(
                    String(localized: "Größte Ausgaben"),
                    actionTitle: canExpand ? (showsAllCategories ? String(localized: "Weniger") : String(localized: "Alle")) : nil,
                    action: canExpand ? { withAnimation(.snappy) { showsAllCategories.toggle() } } : nil
                )
                CategoryShareBar(slices: slices(for: share, colors: colors))
                VStack(spacing: 0) {
                    ForEach(Array(share.top.enumerated()), id: \.element.id) { index, item in
                        Button {
                            onOpenCategory(item)
                        } label: {
                            categoryRow(name: item.name, amount: item.amount, color: colors[index])
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Öffnet die Transaktionen dieser Kategorie")
                    }
                    if share.rest > 0 {
                        categoryRow(name: String(localized: "Rest"), amount: share.rest, color: Self.restColor)
                    }
                }
            }
            .padding(.top, AppSpacing.xxl)
        }
    }

    private static let restColor = CategoryColorToken.gray.pastel

    private func slices(for share: HomeCategoryShare, colors: [Color]) -> [CategoryPieSlice] {
        var slices = share.top.enumerated().map { index, item in
            CategoryPieSlice(id: item.id, name: item.name, amount: item.amount, color: colors[index])
        }
        if share.rest > 0 {
            slices.append(CategoryPieSlice(id: "rest", name: String(localized: "Rest"), amount: share.rest, color: Self.restColor))
        }
        return slices
    }

    private func categoryRow(name: String, amount value: Decimal, color: Color) -> some View {
        HStack(spacing: AppSpacing.s) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(name)
                .font(AppTypography.rowTitle)
                .lineLimit(1)
            Spacer(minLength: AppSpacing.s)
            Text(PrivacyAwareMoney.wholeString(value, currency: model.currency, privacy: privacyState))
                .amountStyle()
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    // MARK: - Konten

    /// Eine Zeile: der Gesamtstand aller Konten, heute. Die einzelnen Konten
    /// stehen auf der Kontenseite.
    @ViewBuilder
    private var accountSection: some View {
        if model.isShowingCurrentMonth, let liquidity = model.liquidity, !liquidity.shares.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                PlainSectionHeader(String(localized: "Konten"), actionTitle: String(localized: "Alle"), action: onShowAccounts)
                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.m) {
                    Text("Gesamtstand")
                        .font(AppTypography.rowTitle)
                    Spacer(minLength: AppSpacing.s)
                    Text(PrivacyAwareMoney.string(liquidity.total, privacy: privacyState))
                        .amountStyle()
                        .foregroundStyle(liquidity.total.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: liquidity.total)
                        .accessibilityIdentifier("dashboard-liquidity-total")
                }
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
            }
            .padding(.top, AppSpacing.xxl)
        }
    }

    // MARK: - Letzte Buchungen

    @ViewBuilder
    private var recentSection: some View {
        let recent = model.isShowingCurrentMonth ? Array(model.recentTransactions.prefix(Self.recentLimit)) : []
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                PlainSectionHeader(String(localized: "Letzte Transaktionen"), actionTitle: String(localized: "Alle"), action: onShowAllTransactions)
                ForEach(recent) { transaction in
                    Button {
                        onOpenTransaction(transaction.id)
                    } label: {
                        TransactionRowView(transaction: transaction, category: model.category(for: transaction))
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, AppSpacing.xxl)
        }
    }

    // MARK: - Bausteine

    private func amount(_ value: Decimal) -> String {
        money(value, model.currency)
    }

    private func money(_ value: Decimal, _ currency: CurrencyCode) -> String {
        PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState)
    }

    private func double(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }
}

/// Rechenweg der Prognose, „Was wäre, wenn“ und Umrechnungshinweis. Der
/// Plan-Tab zeigt alles, die Übersicht nur den Umrechnungshinweis.
struct ForecastDetailsSheet: View {
    let model: DashboardModel
    let snapshot: AnalyticsSnapshot?
    var includesForecast = true
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        NavigationStack {
            Form {
                if includesForecast, let forecast = model.forecast, forecast.confidence != .low {
                    Section {
                        row("Gebuchte Einnahmen", forecast.realizedIncome)
                        row("Erwartete Einnahmen", forecast.expectedIncome)
                        row("Bereits verbraucht", -(forecast.realizedFixedCosts + forecast.realizedVariableSpending))
                        row("Offene Fixkosten", -forecast.expectedFixedCosts)
                        row("Reservierter Budgetrest", -forecast.remainingBudgetReservation)
                        if forecast.plannedSavings != 0 {
                            row("Geplantes Sparen", -forecast.plannedSavings)
                        }
                        row("Noch verfügbar", forecast.availableAmount)
                            .fontWeight(.semibold)
                    }
                    if !model.whatIfCandidates.isEmpty {
                        whatIfSection(base: forecast)
                    }
                }
                if let snapshot {
                    Section {
                        CurrencyConversionNotice(
                            snapshot: snapshot,
                            baseCurrency: model.currency,
                            fxSnapshot: model.fxSnapshot,
                            fxIsLoading: model.fxIsLoading
                        )
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .financeFormStyle()
            .navigationTitle(includesForecast ? Text("So wird gerechnet") : Text("Umrechnung"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ label: LocalizedStringKey, _ value: Decimal) -> some View {
        LabeledContent {
            Text(PrivacyAwareMoney.decimalString(value, currency: model.currency, privacy: privacyState))
                .monospacedDigit()
                .foregroundStyle(value < 0 ? Color.primary : (value > 0 ? AppPalette.positive : Color.secondary))
        } label: {
            Text(label)
        }
    }

    /// Anstehende Zahlungen testweise abwählen oder ändern; nichts wird gespeichert.
    private func whatIfSection(base: ForecastSnapshot) -> some View {
        Section {
            ForEach(model.whatIfCandidates) { commitment in
                HStack(spacing: AppSpacing.s) {
                    Toggle(isOn: Binding(
                        get: { !model.whatIfExcludedCommitmentIDs.contains(commitment.id) },
                        set: { included in
                            if included {
                                model.whatIfExcludedCommitmentIDs.remove(commitment.id)
                            } else {
                                model.whatIfExcludedCommitmentIDs.insert(commitment.id)
                            }
                        }
                    )) {
                        Text(commitment.name).lineLimit(1)
                    }
                    TextField(
                        "Betrag",
                        text: Binding(
                            get: { model.whatIfAmountTexts[commitment.id] ?? "" },
                            set: { model.whatIfAmountTexts[commitment.id] = $0 }
                        ),
                        prompt: Text(DecimalInputField.display(commitment.expectedAmount))
                    )
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 90)
                    .foregroundStyle(model.whatIfAmountIsInvalid(for: commitment.id) ? AppPalette.critical : .primary)
                    .disabled(model.whatIfExcludedCommitmentIDs.contains(commitment.id))
                    .accessibilityLabel(Text("Testbetrag für \(commitment.name)"))
                }
            }
            if let whatIf = model.whatIfForecast {
                LabeledContent("Dann verfügbar") {
                    Text(PrivacyAwareMoney.decimalString(whatIf.availableAmount, currency: model.currency, privacy: privacyState))
                        .monospacedDigit()
                        .fontWeight(.semibold)
                        .foregroundStyle(whatIf.availableAmount < 0 ? AppPalette.critical : Color.primary)
                }
                Button("Zurücksetzen") { model.resetWhatIf() }
            }
        } header: {
            Text("Was wäre, wenn …")
        }
        .accessibilityIdentifier("dashboard-what-if")
    }
}
#endif
