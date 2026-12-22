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
    /// Bankabruf- und Planungshinweise aus dem Host.
    var statusHeader: AnyView?
    var onShowAllTransactions: (() -> Void)?
    let onOpenCategory: (CategoryTotal) -> Void
    let onOpenReviewQueue: () -> Void
    let onOpenImportIssues: (ImportBatch) -> Void
    let onOpenTransaction: (Transaction.ID) -> Void
    let onOpenDay: (Date) -> Void
    var onShowBudgets: (() -> Void)?
    var onShowRecurring: (() -> Void)?
    var onShowAccounts: (() -> Void)?
    var bankRefreshStatus: BankRefreshStatus?
    /// Das Ergebnis stand lange genug da und darf verschwinden.
    var onBankRefreshStatusShown: (() -> Void)?

    @Environment(PrivacyPresentationState.self) private var privacyState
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
                attentionLinks
                if let statusHeader {
                    statusHeader
                        .padding(.top, AppSpacing.m)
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
        .syncRefreshable(includingBanks: true) { await model.load() }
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
                (spentTotal < 0 && !privacyState.hidesAmounts ? Text("Mehr erstattet als ausgegeben") : Text("Ausgegeben"))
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
                    .foregroundStyle(.secondary)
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
        HeroAmountText(value: abs(spentTotal), currency: snapshot.baseCurrency, showsFraction: true)
            .accessibilityIdentifier("dashboard-available-amount")
    }

    /// „121 € mehr als im November bis heute“: der Abstand zum Vormonat am
    /// gleichen Tag. Ohne Vormonat oder bei Gleichstand keine Zeile.
    private var subline: String? {
        guard let pace = model.spendingPace, let previous = model.comparisonSpending, let previousMonthName else { return nil }
        let difference = pace.currentTotal - previous
        guard difference != 0 else { return nil }
        let text = PrivacyAwareMoney.decimalString(abs(difference), currency: snapshot.baseCurrency, privacy: privacyState)
        if model.isShowingCurrentMonth {
            return difference > 0
                ? String(localized: "\(text) mehr als im \(previousMonthName) bis heute")
                : String(localized: "\(text) weniger als im \(previousMonthName) bis heute")
        }
        return difference > 0
            ? String(localized: "\(text) mehr als im \(previousMonthName)")
            : String(localized: "\(text) weniger als im \(previousMonthName)")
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
                SpendingPaceChart(model: model, pace: pace, compact: true)
                    .chartYScale(domain: Self.chartMinimum(pace)...Self.chartMaximum(pace))
                    .sensoryFeedback(.selection, trigger: model.selectedPaceDay)
                    .frame(height: 130)
                PaceDayFooter(model: model, onOpenDay: onOpenDay) {
                    legend(pace)
                }
                .font(.subheadline)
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
            legendItem(color: AppPalette.spent, title: currentMonthName ?? "")
            if pace.previousAtSameDay != nil, let previousMonthName {
                legendItem(color: Color.secondary.opacity(0.6), title: previousMonthName)
            }
        }
        .font(AppTypography.sectionSubtitle)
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

    // MARK: - Hinweise

    /// Was Aufmerksamkeit braucht: bis zu drei ausblendbare Hinweise. Sie gelten für heute und stehen deshalb nur
    /// beim laufenden Monat.
    @ViewBuilder
    private var noticeSection: some View {
        let highlights = model.isShowingCurrentMonth ? model.homeHighlights : []
        if !highlights.isEmpty {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                ForEach(highlights) { highlight in
                    highlightRow(highlight)
                }
            }
            .padding(.top, AppSpacing.m)
            .animation(.snappy, value: highlights.map(\.id))
        }
    }

    /// Eine Zeile unter der Kurve: nicht importierte Zeilen links, offene
    /// Prüfungen rechts. Was nicht nebeneinander passt, steht untereinander.
    @ViewBuilder
    private var attentionLinks: some View {
        let batch = model.lastImportBatch.flatMap { $0.failedCount > 0 ? $0 : nil }
        let reviewCount = model.reviewSummary.totalCount
        if batch != nil || reviewCount > 0 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    if let batch {
                        importIssuesLink(batch)
                        Spacer(minLength: AppSpacing.m)
                    }
                    if reviewCount > 0 { reviewLink(count: reviewCount) }
                }
                .lineLimit(1)
                VStack(alignment: .leading, spacing: 0) {
                    if let batch { importIssuesLink(batch) }
                    if reviewCount > 0 { reviewLink(count: reviewCount) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, AppSpacing.m)
        }
    }

    private func importIssuesLink(_ batch: ImportBatch) -> some View {
        let title = DashboardView.importIssueTitle(for: batch)
        return Button { onOpenImportIssues(batch) } label: {
            attentionLabel(title, warns: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityHint("Zeigt die fehlgeschlagenen Zeilen und ihre Gründe.")
        .accessibilityIdentifier("dashboard-import-issues")
    }

    private func reviewLink(count: Int) -> some View {
        Button(action: onOpenReviewQueue) {
            attentionLabel(String(localized: "\(count) zu prüfen"), warns: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(DashboardView.reviewQueueLabel(for: model.reviewSummary))
        .accessibilityHint("Öffnet die Prüfliste zum Kategorisieren und Bestätigen.")
        .accessibilityIdentifier("dashboard-review-queue")
    }

    private func attentionLabel(_ title: String, warns: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if warns {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(AppPalette.warning)
            }
            Text(title)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
            Image(systemName: "chevron.right")
                .font(AppTypography.sectionSubtitle.weight(.semibold))
                .foregroundStyle(AppPalette.brand)
        }
        .font(.body)
        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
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
                            .font(AppTypography.sectionSubtitle.weight(.semibold))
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
                    .font(AppTypography.sectionSubtitle.weight(.semibold))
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
                color: AppPalette.warning,
                title: String(localized: "\(name) überfällig seit \(AppDateFormatter.weekdayDay(occurrence.scheduledDate))"),
                action: onShowRecurring
            )
        case .budget(let row):
            return HighlightContent(
                systemImage: "exclamationmark.circle.fill",
                color: AppPalette.critical,
                title: String(localized: "\(row.name): \(PrivacyAwareMoney.wholeString(-row.signedRemaining, currency: row.currency, privacy: privacyState)) drüber"),
                action: onShowBudgets
            )
        case .insight(let insight):
            let transactionID = insight.transactionIDs.first
            return HighlightContent(
                systemImage: insight.kind.systemImage,
                color: AppPalette.warning,
                title: insight.title,
                detail: privacyState.hidesAmounts ? String(localized: "Beträge verborgen") : insight.detail,
                action: transactionID.map { id in { onOpenTransaction(id) } }
            )
        }
    }

    // MARK: - Größte Ausgaben

    @ViewBuilder
    private var categorySection: some View {
        if let share = model.homeCategoryShare(limit: showsAllCategories ? nil : Self.collapsedCategoryLimit) {
            let colors = share.top.map { item in
                CategoryColorToken.color(for: item.categoryID.flatMap { model.categoriesByID[$0] })
            }
            let canExpand = showsAllCategories || share.rest > 0
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                PlainSectionHeader(
                    String(localized: "Größte Ausgaben"),
                    actionTitle: canExpand ? (showsAllCategories ? String(localized: "Weniger") : String(localized: "Mehr")) : nil,
                    actionAccessibilityLabel: showsAllCategories
                        ? String(localized: "Weniger Kategorien anzeigen")
                        : String(localized: "Alle Kategorien anzeigen"),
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
                        categoryRow(name: String(localized: "Weitere"), amount: share.rest, color: Self.restColor)
                    }
                }
            }
            .padding(.top, AppSpacing.xxl)
        }
    }

    private static let restColor = CategoryColorToken.gray.color

    private func slices(for share: HomeCategoryShare, colors: [Color]) -> [CategoryPieSlice] {
        var slices = share.top.enumerated().map { index, item in
            CategoryPieSlice(id: item.id, name: item.name, amount: item.amount, color: colors[index])
        }
        if share.rest > 0 {
            slices.append(CategoryPieSlice(id: "rest", name: String(localized: "Weitere"), amount: share.rest, color: Self.restColor))
        }
        return slices
    }

    private func categoryRow(name: String, amount value: Decimal, color: Color) -> some View {
        PlainAdaptiveRow {
            HStack(spacing: AppSpacing.s) {
                Circle().fill(color).frame(width: ColorDot.size, height: ColorDot.size)
                Text(name).font(AppTypography.rowTitle)
            }
        } trailing: {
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
                PlainSectionHeader(
                    String(localized: "Konten"),
                    actionTitle: String(localized: "Alle"),
                    actionAccessibilityLabel: String(localized: "Alle Konten"),
                    action: onShowAccounts
                )
                PlainAdaptiveRow {
                    Text("Gesamtstand")
                        .font(AppTypography.rowTitle)
                } trailing: {
                    Text(PrivacyAwareMoney.string(liquidity.total, privacy: privacyState))
                        .amountStyle()
                        .foregroundStyle(liquidity.total.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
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
                PlainSectionHeader(
                    String(localized: "Letzte Transaktionen"),
                    actionTitle: String(localized: "Alle"),
                    actionAccessibilityLabel: String(localized: "Alle Transaktionen"),
                    action: onShowAllTransactions
                )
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

    private func money(_ value: Decimal, _ currency: CurrencyCode) -> String {
        PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState)
    }
}

/// Rechenweg des Plans, „Was wäre, wenn“ und Umrechnungshinweis. Der
/// Plan-Tab zeigt alles, die Übersicht nur den Umrechnungshinweis.
struct ForecastDetailsSheet: View {
    let model: DashboardModel
    let snapshot: AnalyticsSnapshot?
    var includesForecast = true
    @State private var expanded: Component?

    private enum Component: String {
        case income, spending, fixedCosts
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        NavigationStack {
            Form {
                if includesForecast, let plan = model.plan {
                    let details = plan.forecast.breakdown
                    Section {
                        if let amount = plan.amount {
                            component(.income, "Betrag", amount, plan.basis == .income ? details.income : [:])
                        }
                        component(.spending, "Bereits ausgegeben", plan.amount == nil ? plan.spent : -plan.spent, details.spending)
                        if let free = plan.free {
                            component(.fixedCosts, "Offene Zahlungen", -plan.open, details.fixedCosts)
                            row(free < 0 ? "Drüber" : "Noch frei", abs(free))
                                .fontWeight(.semibold)
                                .accessibilityIdentifier("plan-calculation-result")
                        }
                    } header: {
                        Text(BudgetOverviewPresentation.periodRange(plan.period.interval))
                    } footer: {
                        if plan.daysRemaining > 1, let free = plan.free, free > 0,
                           let perDay = plan.freePerDay, !privacyState.hidesAmounts {
                            let daily = PrivacyAwareMoney.decimalString(
                                perDay, currency: model.currency, privacy: privacyState
                            )
                            LabeledContent("\(plan.daysRemaining) Tage inkl. heute") {
                                Text("\(daily) pro Tag").monospacedDigit()
                            }
                        }
                    }
                    if let excluded = SpendingPlanPresentation.excluded(plan) {
                        Text(excluded).font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
                    }
                    if !model.whatIfCandidates.isEmpty, !privacyState.hidesAmounts {
                        whatIfSection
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
        .presentationDetents(includesForecast ? [.fraction(0.66), .large] : [.medium, .large])
        .onDisappear { if includesForecast { model.resetWhatIf() } }
    }

    @ViewBuilder
    private func component(
        _ id: Component, _ title: LocalizedStringKey, _ amount: Decimal, _ entries: [String: Decimal]
    ) -> some View {
        if entries.isEmpty {
            row(title, amount)
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { expanded == id },
                set: { expanded = $0 ? id : nil }
            )) {
                ForEach(entries.sorted { lhs, rhs in
                    abs(lhs.value) == abs(rhs.value)
                        ? lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending
                        : abs(lhs.value) > abs(rhs.value)
                }, id: \.key) { entry in
                    LabeledContent {
                        money(entry.value)
                    } label: {
                        Text(verbatim: entry.key)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            } label: {
                row(title, amount, alignsWithDisclosure: false)
            }
            .accessibilityIdentifier("plan-forecast-\(id.rawValue)")
        }
    }

    private func money(_ value: Decimal) -> some View {
        Text(PrivacyAwareMoney.decimalString(value, currency: model.currency, privacy: privacyState))
            .monospacedDigit()
    }

    private func row(
        _ label: LocalizedStringKey, _ value: Decimal, alignsWithDisclosure: Bool = true
    ) -> some View {
        LabeledContent {
            money(value)
        } label: {
            Text(label)
        }
        // Platz für das native Aufklappsymbol auch bei reinen Summenzeilen.
        .padding(.trailing, alignsWithDisclosure ? 20 : 0)
    }

    /// Anstehende Zahlungen testweise abwählen oder ändern; nichts wird gespeichert.
    private var whatIfSection: some View {
        Section {
            NavigationLink("Was wäre, wenn …") {
                Form {
                    if !privacyState.hidesAmounts, let base = model.plan {
                        Section {
                            ForEach(model.whatIfCandidates) { commitment in
                                scenarioRow(commitment)
                            }
                        } header: {
                            Text(BudgetOverviewPresentation.periodRange(base.period.interval))
                        }
                        Section {
                            let scenario = model.whatIfPlan
                            let free = (scenario ?? base).free ?? 0
                            row(free < 0 ? "Dann drüber" : "Dann frei", abs(free), alignsWithDisclosure: false)
                                .fontWeight(.semibold)
                            if scenario != nil {
                                Button("Zurücksetzen") { model.resetWhatIf() }
                            }
                        } footer: {
                            Text("Nur zur Vorschau. Der Plan bleibt unverändert.")
                        }
                    }
                }
                .financeFormStyle()
                .navigationTitle("Was wäre, wenn …")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Fertig") { dismiss() }
                    }
                }
            }
            .accessibilityIdentifier("dashboard-what-if")
        }
    }

    private func scenarioRow(_ commitment: RecurringCommitment) -> some View {
        HStack(spacing: AppSpacing.s) {
            Text(commitment.name)
            Spacer(minLength: 0)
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
            .frame(width: 92)
            .foregroundStyle(model.whatIfAmountIsInvalid(for: commitment.id) ? AppPalette.critical : .primary)
            .disabled(model.whatIfExcludedCommitmentIDs.contains(commitment.id))
            .accessibilityLabel(Text("Testbetrag für \(commitment.name)"))
            Text(verbatim: DecimalInputField.currencySymbol(commitment.currency))
                .foregroundStyle(.secondary)
            Toggle(commitment.name, isOn: Binding(
                get: { !model.whatIfExcludedCommitmentIDs.contains(commitment.id) },
                set: { included in
                    if included {
                        model.whatIfExcludedCommitmentIDs.remove(commitment.id)
                    } else {
                        model.whatIfExcludedCommitmentIDs.insert(commitment.id)
                    }
                }
            ))
            .labelsHidden()
            .fixedSize()
        }
    }
}
#endif
