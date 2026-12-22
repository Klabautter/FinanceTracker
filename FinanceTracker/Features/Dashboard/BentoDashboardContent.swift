import SwiftUI

/// Übersicht: Ausgabenverlauf vs. Vormonat als Herzstück, darunter klare
/// Plus/Minus-Kennzahlen, Planung, Budgets, Termine, Kategorien und Buchungen.
struct BentoDashboardContent: View {
    let model: DashboardModel
    let snapshot: AnalyticsSnapshot
    /// Bank-/Kurs-/Planungshinweise aus dem Host (optional).
    var statusHeader: AnyView?
    var onShowAllTransactions: (() -> Void)?
    let onOpenCategory: (CategoryTotal) -> Void
    let onOpenReviewQueue: () -> Void
    let onOpenImportIssues: (ImportBatch) -> Void
    let onOpenTransaction: (Transaction.ID) -> Void
    @Environment(PrivacyPresentationState.self) private var privacyState
    @State private var showsCalculation = false
    @State private var showsWhatIf = false
    @State private var showsPlanAmount = false
    var onOpenDay: (Date) -> Void
    var scrollsContent = true
    var onShowBudgets: (() -> Void)?
    var onShowRecurring: (() -> Void)?
    var onShowAccounts: (() -> Void)?
    /// iPhone: Bankabruf läuft / eben fertig (Zeile unter der großen Zahl).
    var bankRefreshStatus: BankRefreshStatus?
    var onBankRefreshStatusShown: (() -> Void)?

    var body: some View {
        #if os(iOS)
        // iPhone: eigene, reduzierte Übersicht (eine Zahl + was Aufmerksamkeit braucht).
        IOSHomeView(
            model: model,
            snapshot: snapshot,
            statusHeader: statusHeader,
            onShowAllTransactions: onShowAllTransactions,
            onOpenCategory: onOpenCategory,
            onOpenReviewQueue: onOpenReviewQueue,
            onOpenImportIssues: onOpenImportIssues,
            onOpenTransaction: onOpenTransaction,
            onOpenDay: onOpenDay,
            onShowBudgets: onShowBudgets,
            onShowRecurring: onShowRecurring,
            onShowAccounts: onShowAccounts,
            bankRefreshStatus: bankRefreshStatus,
            onBankRefreshStatusShown: onBankRefreshStatusShown
        )
        #else
        if scrollsContent {
            ScrollView { stack }
                .syncRefreshable(includingBanks: true) { await model.load() }
                .workspaceCanvas()
        } else {
            stack
        }
        #endif
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: AppLayout.sectionSpacing) {
            #if os(macOS)
            PageHeader(monthTitle) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: AppSpacing.m) {
                        monthSwitcher
                        attentionButtons
                    }
                    VStack(alignment: .leading, spacing: AppSpacing.s) {
                        monthSwitcher
                        attentionButtons
                    }
                }
            }
            .padding(.bottom, AppSpacing.xs)
            if let statusHeader {
                statusHeader
            }
            monthCard
            #endif
            #if os(macOS)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: AppSpacing.l) {
                    // Der laufende Monat steht im Mittelpunkt; der Verlauf über
                    // mehrere Monate (Cashflow) gehört in die Analyse.
                    VStack(alignment: .leading, spacing: AppSpacing.l) {
                        ledgerTile
                        allocationSection
                    }
                    .frame(minWidth: 460, maxWidth: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: AppSpacing.l) {
                        sideSections
                    }
                    .frame(minWidth: 300, idealWidth: 360, maxWidth: 400, alignment: .topLeading)
                }
                .frame(minWidth: 800)

                VStack(alignment: .leading, spacing: AppLayout.sectionSpacing) {
                    sideSections
                    allocationSection
                    ledgerTile
                }
            }
            #endif
        }
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        .padding(.vertical, AppLayout.pageVerticalPadding)
        .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .workspaceCanvas()
    }

    /// Was Aufmerksamkeit braucht, dann was noch frei ist, der Gesamtstand
    /// und die einzelnen Budgets und Termine.
    @ViewBuilder
    private var sideSections: some View {
        if !model.insights.isEmpty { insightsSection }
        planningSection
        if let liquidity = model.liquidity { liquidityRow(liquidity) }
        if !model.budgetProgresses.isEmpty { budgetSection }
        if !model.upcomingOccurrences.isEmpty { upcomingSection }
    }

    private var monthTitle: String {
        guard let interval = model.dashboardInterval else { return String(localized: "Dein Monat") }
        return AppDateFormatter.monthYear(interval.start)
    }

    /// Monatswechsel: zurück, vor (nur bis zum laufenden Monat) und Sprung
    /// zum aktuellen Monat.
    private var monthSwitcher: some View {
        HStack(spacing: AppSpacing.xs) {
            if !model.isShowingCurrentMonth {
                Button {
                    Task { await model.showCurrentMonth() }
                } label: {
                    // Einzeilig: Zweizeilig quetscht der Knopf die Pfeile.
                    Text("Aktueller Monat")
                        .lineLimit(1)
                        .fixedSize()
                }
                .secondaryActionStyle()
                .accessibilityIdentifier("dashboard-month-current")
            }
            Button {
                Task { await model.showPreviousMonth() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .secondaryActionStyle()
            .help("Vorheriger Monat")
            .accessibilityLabel("Vorheriger Monat")
            .accessibilityIdentifier("dashboard-month-previous")
            Button {
                Task { await model.showNextMonth() }
            } label: {
                Image(systemName: "chevron.right")
            }
            .secondaryActionStyle()
            .disabled(model.isShowingCurrentMonth)
            .help("Nächster Monat")
            .accessibilityLabel("Nächster Monat")
            .accessibilityIdentifier("dashboard-month-next")
        }
    }

    /// Ohne Anlass gar nichts: Eine leere Reihe rückte die Pfeile vom Rand.
    @ViewBuilder
    private var attentionButtons: some View {
        let batch = model.lastImportBatch.flatMap { $0.failedCount > 0 ? $0 : nil }
        let needsReview = model.reviewSummary.totalCount > 0
        if batch != nil || needsReview {
            HStack(spacing: AppSpacing.s) {
                if let batch { importIssuesButton(batch) }
                if needsReview { reviewButton }
            }
        }
    }

    private func importIssuesButton(_ batch: ImportBatch) -> some View {
        let title = DashboardView.importIssueTitle(for: batch)
        return Button { onOpenImportIssues(batch) } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppPalette.warning)
                Text(title).lineLimit(1)
            }
            .fixedSize()
        }
        .secondaryActionStyle()
        .help("Zeigt die fehlgeschlagenen Zeilen und ihre Gründe.")
        .accessibilityLabel(Text(title))
        .accessibilityHint("Zeigt die fehlgeschlagenen Zeilen und ihre Gründe.")
        .accessibilityIdentifier("dashboard-import-issues")
    }

    private var reviewButton: some View {
        let count = model.reviewSummary.totalCount
        return Button(action: onOpenReviewQueue) {
            Text("\(count) zu prüfen")
                .lineLimit(1)
                .fixedSize()
        }
        .secondaryActionStyle()
        // Der wichtigste Grund bleibt beim Zeigen und für VoiceOver da.
        .help(DashboardView.reviewQueueLabel(for: model.reviewSummary))
        .accessibilityLabel(DashboardView.reviewQueueLabel(for: model.reviewSummary))
        .accessibilityIdentifier("dashboard-review-queue")
        .accessibilityHint("Öffnet die Prüfliste zum Kategorisieren und Bestätigen.")
    }

    // MARK: - Hero: Ausgabenverlauf

    /// Verlauf und Kennzahlen des Monats in einer Karte.
    private var monthCard: some View {
        VStack(alignment: .leading, spacing: AppSpacing.l) {
            paceHero
            Rectangle().fill(AppPalette.hairline).frame(height: 1)
            headlineMetricsRow
        }
        #if os(macOS)
        .financeCard(padding: 22)
        #else
        .financeCard(padding: AppLayout.cardPadding)
        #endif
    }

    private var paceHero: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: AppSpacing.xl) {
                paceSummary.frame(width: 270, alignment: .leading)
                paceChart
            }
            .frame(minWidth: 640)
            VStack(alignment: .leading, spacing: AppLayout.contentSpacing) {
                paceSummary
                paceChart
            }
        }
    }

    private var paceSummary: some View {
        let total = model.spendingPace?.currentTotal ?? snapshot.totalSpending
        let netCredit = total < 0 && !privacyState.hidesAmounts
        return VStack(alignment: .leading, spacing: AppSpacing.s) {
            if netCredit {
                Text("Mehr erstattet als ausgegeben").eyebrowStyle()
            } else {
                Text("Ausgegeben").eyebrowStyle()
            }
            Text(amountString(abs(total)))
                .font(AppTypography.heroMetric)
                .tracking(-0.8)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            totalNote(isNet: !showsSeparateSpending && !netCredit)
            // Ohne Ausgaben in beiden Monaten gibt es nichts zu vergleichen.
            if let previous = model.comparisonSpending, total != 0 || previous != 0 {
                paceDifference(total - previous)
            }
            Spacer(minLength: AppSpacing.s)
            PaceDayFooter(model: model, onOpenDay: onOpenDay) {
                if let start = model.dashboardInterval?.start {
                    HStack(spacing: AppSpacing.m) {
                        legendItem(color: AppPalette.spent, dashed: false, title: start.formatted(.dateTime.month(.wide)))
                        if let previous = Calendar.current.date(byAdding: .month, value: -1, to: start) {
                            legendItem(color: .secondary, dashed: true, title: previous.formatted(.dateTime.month(.wide)))
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
            }
            .font(model.selectedPaceDay == nil ? AppTypography.metadata : .callout)
        }
    }

    /// „netto nach Erstattungen, USD umgerechnet“. Die Umrechnung steht auch
    /// dann da, wenn der erste Teil entfällt; Anzahl und Kursstand nennt der
    /// Hinweis beim Zeigen. Fehlende oder veraltete Kurse stehen weiter oben.
    @ViewBuilder
    private func totalNote(isNet: Bool) -> some View {
        let conversion = CurrencyConversionNotice(
            snapshot: snapshot,
            baseCurrency: model.currency,
            fxSnapshot: model.fxSnapshot,
            fxIsLoading: model.fxIsLoading
        )
        let net = isNet ? String(localized: "netto nach Erstattungen") : nil
        let converted = conversion.ordinaryConversion.map { String(localized: "\($0) umgerechnet") }
        let parts = [net, converted].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: ", "))
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(converted == nil ? "" : conversion.explanation.joined(separator: "\n"))
                .accessibilityLabel(([net] + (converted == nil ? [] : conversion.explanation))
                    .compactMap { $0 }.joined(separator: ", "))
        }
    }

    /// Der Abstand zum Vormonat, ohne Wertung durch Farbe oder Pfeil.
    private func paceDifference(_ delta: Decimal) -> some View {
        let isMore = delta > 0
        let text: String
        if delta == 0 {
            text = String(localized: "Gleich viel wie im Vormonat")
        } else {
            let amount = amountString(abs(delta))
            text = isMore
                ? String(localized: "\(amount) mehr als im Vormonat")
                : String(localized: "\(amount) weniger als im Vormonat")
        }
        return (model.isShowingCurrentMonth ? Text("\(text) bis heute") : Text(text))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func legendItem(color: Color, dashed: Bool, title: String) -> some View {
        HStack(spacing: 6) {
            // Eine echte Linie statt eines umrandeten Kapsel-Umrisses: Dessen
            // Ober- und Unterkante ergaben gestrichelt kleine Kringel.
            Path { path in
                path.move(to: CGPoint(x: 1, y: 1))
                path.addLine(to: CGPoint(x: 17, y: 1))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: dashed ? .butt : .round, dash: dashed ? [4, 3] : []))
            .frame(width: 18, height: 2)
            Text(title)
        }
    }

    @ViewBuilder
    private var paceChart: some View {
        if let pace = model.spendingPace, !pace.current.isEmpty {
            SpendingPaceChart(model: model, pace: pace, compact: false)
                .frame(minHeight: 170, maxHeight: 190)
        } else {
            Text("Noch keine Ausgaben in diesem Monat.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 170)
        }
    }

    // MARK: - Kennzahlen

    /// Nur wenn der Verlauf eine andere Zeitspanne abdeckt, ist die
    /// Gesamtsumme eine eigenständige Information.
    private var showsSeparateSpending: Bool {
        guard let pace = model.spendingPace else { return false }
        return pace.currentTotal != snapshot.totalSpending
    }

    private var headlineMetrics: [MetricStripItem] {
        var metrics = [
            MetricStripItem(label: String(localized: "Einnahmen"), value: signedAmount(snapshot.totalIncome), tone: snapshot.totalIncome == 0 || privacyState.hidesAmounts ? .neutral : .positive)
        ]
        if showsSeparateSpending {
            metrics.append(MetricStripItem(label: String(localized: "Ausgegeben"), value: PrivacyAwareMoney.decimalString(snapshot.totalSpending, currency: snapshot.baseCurrency, privacy: privacyState), caption: String(localized: "netto nach Erstattungen")))
        }
        metrics += [
            MetricStripItem(
                label: String(localized: "Saldo"),
                value: signedAmount(snapshot.netCashflow),
                tone: snapshot.netCashflow < 0 && !privacyState.hidesAmounts ? .critical : .neutral
            )
        ]
        if snapshot.pendingCount > 0 {
            metrics.append(MetricStripItem(
                id: "pending",
                label: String(localized: "Vorgemerkt · \(snapshot.pendingCount)"),
                value: amountString(snapshot.pendingAmount),
                tone: .neutral
            ))
        }
        metrics.append(CashbackPresentation.metric(snapshot.cashbackTotals, baseCurrency: model.currency, privacy: privacyState))
        return metrics
    }

    /// Eine Reihe unter der Kurve; in schmalen Fenstern zwei je Zeile.
    private var headlineMetricsRow: some View {
        let metrics = headlineMetrics
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: AppSpacing.l) {
                ForEach(metrics) { headlineMetric($0) }
            }
            .frame(minWidth: CGFloat(metrics.count) * AppLayout.metricMinimumWidth)
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                ForEach(Array(MetricStrip.pairs(metrics).enumerated()), id: \.offset) { _, pair in
                    HStack(alignment: .top, spacing: AppSpacing.l) {
                        ForEach(pair) { headlineMetric($0) }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func headlineMetric(_ metric: MetricStripItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(metric.label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(metric.value)
                .accessibilityLabel(metric.accessibilityValue ?? metric.value)
                .font(AppTypography.rowMetric)
                .monospacedDigit()
                .foregroundStyle(metric.tone.foregroundColor)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let caption = metric.caption {
                Text(caption)
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func signedAmount(_ value: Decimal) -> String {
        PrivacyAwareMoney.signedTotal(value, kind: .balance, currency: snapshot.baseCurrency, privacy: privacyState)
    }



    // MARK: - Gesamtstand

    /// Eine Zeile, die zu den Konten führt. Aufteilung und Hinweise stehen
    /// dort; hier nur, was in der Summe fehlt.
    @ViewBuilder
    private func liquidityRow(_ liquidity: LiquidityOverview) -> some View {
        let missing = (liquidity.withoutBalance + liquidity.unconvertible).map(\.account.name)
        let missingText = missing.isEmpty ? nil : String(localized: "ohne \(missing.joined(separator: ", "))")
        let content = HStack(spacing: AppSpacing.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Gesamtstand").font(AppTypography.sectionTitle)
                if let missingText {
                    Text(missingText)
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: AppSpacing.s)
            Text(PrivacyAwareMoney.string(liquidity.total, privacy: privacyState))
                .font(AppTypography.rowMetric)
                .monospacedDigit()
                .foregroundStyle(liquidity.total.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : Color.primary)
                .lineLimit(1)
                .fixedSize()
            if onShowAccounts != nil {
                Image(systemName: "chevron.right")
                    .font(AppTypography.metadata.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .financeCard()
        .contentShape(Rectangle())
        let label = [
            String(localized: "Gesamtstand"),
            PrivacyAwareMoney.accessibilityLabel(liquidity.total, privacy: privacyState, signed: true),
            missingText,
        ].compactMap { $0 }.joined(separator: ", ")
        Group {
            if let onShowAccounts {
                Button(action: onShowAccounts) { content }
                    .buttonStyle(.plain)
                    .accessibilityHint("Öffnet die Konten")
            } else {
                content.accessibilityElement(children: .ignore)
            }
        }
        .help("Liquide Mittel aller Konten")
        .accessibilityLabel(label)
        .accessibilityIdentifier("dashboard-liquidity-total")
    }

    @ViewBuilder
    private var planningSection: some View {
        if let plan = model.plan {
            PageSection(SpendingPlanPresentation.caption(plan)) {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    HStack(alignment: .firstTextBaseline, spacing: AppSpacing.m) {
                        Text(amountString(SpendingPlanPresentation.headline(plan)))
                            .font(AppTypography.largeMetric)
                            .monospacedDigit()
                            .accessibilityIdentifier("dashboard-available-amount")
                        Spacer(minLength: 0)
                        if let perDay = SpendingPlanPresentation.perDay(plan, currency: model.currency, privacy: privacyState) {
                            Text(perDay)
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                        }
                    }
                    SpendingPlanUsage(plan: plan, currency: model.currency) { showsPlanAmount = true }
                        .font(AppTypography.metadata)
                    if let excluded = SpendingPlanPresentation.excluded(plan) {
                        Text(excluded).font(AppTypography.metadata).foregroundStyle(.secondary)
                    }
                    if plan.amount != nil { forecastDetails(plan) }
                }
            }
            .sheet(isPresented: $showsPlanAmount) { SpendingPlanAmountSheet(model: model) }
        }
    }

    /// Rechenweg und „Was wäre, wenn“ zum Plan.
    @ViewBuilder
    private func forecastDetails(_ plan: SpendingPlan) -> some View {
        DisclosureGroup(isExpanded: $showsCalculation) {
            VStack(spacing: 6) {
                calculationRow("Betrag", plan.amount ?? 0)
                calculationRow("Bereits ausgegeben", -plan.spent)
                calculationRow("Offene Zahlungen", -plan.open)
                Divider()
                calculationRow(plan.isOverAmount ? "Drüber" : "Noch frei", abs(plan.free ?? 0))
                    .fontWeight(.semibold)
            }
            .padding(.top, AppSpacing.s)
        } label: {
            Text("So wird gerechnet")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
        }
        if !model.whatIfCandidates.isEmpty {
            whatIfDisclosure(base: plan)
        }
    }

    /// „Was wäre, wenn": anstehende Zahlungspläne testweise abwählen oder
    /// ihren Betrag ändern und den neuen freien Betrag und die Reichweite
    /// sofort sehen. Nichts wird gespeichert.
    private func whatIfDisclosure(base: SpendingPlan) -> some View {
        DisclosureGroup(isExpanded: $showsWhatIf) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.whatIfCandidates) { commitment in
                    // Betragsfeld neben dem Häkchen, nicht in dessen Beschriftung:
                    // Ein Klick ins Feld soll den Plan nicht abwählen.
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
                        #if os(macOS)
                        .toggleStyle(.checkbox)
                        #endif
                        Spacer(minLength: AppSpacing.s)
                        // Leer = Betrag des Plans; eine Zahl rechnet testweise damit.
                        TextField(
                            "Betrag",
                            text: Binding(
                                get: { model.whatIfAmountTexts[commitment.id] ?? "" },
                                set: { model.whatIfAmountTexts[commitment.id] = $0 }
                            ),
                            prompt: Text(DecimalInputField.display(commitment.expectedAmount))
                        )
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 84)
                        .foregroundStyle(model.whatIfAmountIsInvalid(for: commitment.id) ? AppPalette.critical : .primary)
                        .disabled(model.whatIfExcludedCommitmentIDs.contains(commitment.id))
                        .accessibilityLabel(Text("Testbetrag für \(commitment.name)"))
                        Text(commitment.direction == .expense ? "Ausgabe" : "Einnahme")
                            .foregroundStyle(.secondary)
                            .frame(width: 58, alignment: .leading)
                    }
                    .font(AppTypography.metadata)
                }
                if let whatIf = model.whatIfPlan, let free = whatIf.free {
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        Text(free < 0 ? "Dann drüber" : "Dann frei").font(AppTypography.metadata.weight(.semibold))
                        Spacer(minLength: AppSpacing.m)
                        Text(amountString(abs(free)))
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                    }
                    Text(String(localized: "\(amountString(free - (base.free ?? 0))) gegenüber dem Plan"))
                        .font(AppTypography.compactMetadata)
                        .foregroundStyle(.secondary)
                    if let whatIfRunway = model.whatIfRunway,
                       let runwayText = LiquidityPresentation.runwayText(whatIfRunway) {
                        Text(String(localized: "\(runwayText) (auf Dauer gerechnet)"))
                            .font(AppTypography.compactMetadata)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("dashboard-what-if-runway")
                    }
                    Button("Zurücksetzen") { model.resetWhatIf() }
                        .controlSize(.small)
                }
            }
            .padding(.top, AppSpacing.s)
        } label: {
            Text("Was wäre, wenn …")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("dashboard-what-if")
    }

    private func calculationRow(_ label: LocalizedStringKey, _ amount: Decimal) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: AppSpacing.m)
            Text(amountString(amount))
                .monospacedDigit()
        }
        .font(AppTypography.metadata)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Auffälligkeiten

    /// Auffälligkeiten, die die App von sich aus meldet.
    private var insightsSection: some View {
        PageSection(String(localized: "Aufgefallen")) {
            VStack(alignment: .leading, spacing: AppSpacing.m) {
                ForEach(model.insights) { insight in
                    HStack(alignment: .top, spacing: AppSpacing.s) {
                        Image(systemName: insight.kind.systemImage)
                            .foregroundStyle(AppPalette.warning)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(insight.title)
                                .font(.callout.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(privacyState.hidesAmounts ? String(localized: "Beträge verborgen") : insight.detail)
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Button {
                            model.dismissInsight(insight)
                        } label: {
                            Image(systemName: "xmark")
                                .font(AppTypography.metadata.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Hinweis ausblenden: \(insight.title)")
                        .help("Ausblenden")
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
    }

    // MARK: - Budgets

    private var budgetSection: some View {
        PageSection(String(localized: "Budgets")) {
            VStack(alignment: .leading, spacing: AppSpacing.l) {
                ForEach(model.attentionBudgets) { progress in
                    budgetRow(progress)
                }
            }
        } accessory: {
            if let onShowBudgets {
                SectionLinkButton(String(localized: "Alle"), action: onShowBudgets)
                    .accessibilityLabel("Alle Budgets anzeigen")
            }
        }
    }

    private func budgetRow(_ progress: BudgetProgress) -> some View {
        // Dieselbe Einstufung wie auf der Budget-Seite (Hochrechnung statt
        // fester 85-%-Schwelle), damit beide Stellen übereinstimmen.
        let row = BudgetOverviewRow(progress)
        let category = progress.budget.leadCategory(in: model.categoriesByID)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: AppSpacing.s) {
                IconTile(systemName: progress.budget.systemIconName, color: CategoryColorToken.budgetColor(category: category), size: 26)
                Text(progress.budget.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: AppSpacing.s)
                if progress.spent >= 0 {
                    Text(Self.percentText(spent: progress.spent, limit: progress.effectiveLimit))
                        .font(AppTypography.metadata.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(row.status == .onTrack ? Color.secondary : row.status.color)
                }
            }
            BudgetProgressBar(
                progress: progress,
                category: category,
                marker: BudgetOverviewPresentation.expectedFraction(for: progress)
            )
            .accessibilityLabel("Vom Budget \(progress.budget.name) ausgegeben")
            HStack {
                if progress.spent < 0 {
                    Text(BudgetOverviewPresentation.creditLabel(money(-progress.spent, currency: progress.currency)))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(money(progress.spent, currency: progress.currency)) von \(money(progress.effectiveLimit, currency: progress.currency))")
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: AppSpacing.s)
                if progress.isOverBudget {
                    Text("\(money(progress.spent - progress.effectiveLimit, currency: progress.currency)) drüber")
                        .fontWeight(.medium)
                        .foregroundStyle(AppPalette.critical)
                } else {
                    Text("\(money(progress.effectiveLimit - progress.spent, currency: progress.currency)) übrig")
                        .foregroundStyle(.secondary)
                }
            }
            .font(AppTypography.metadata)
            .monospacedDigit()
            if let overrun = BudgetOverviewPresentation.overrunLabel(for: row, privacy: privacyState) {
                Text(overrun)
                    .font(AppTypography.metadata.monospacedDigit())
                    .foregroundStyle(AppPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(row.depletionDay.map {
                        String(localized: "Beim aktuellen Tempo ist es am \($0.formatted(.dateTime.day().month(.wide))) aufgebraucht.")
                    } ?? "")
            }
            if !progress.excludedCurrencies.isEmpty {
                Text("Ohne Kurs: \(progress.excludedCurrencies.map(\.rawValue).sorted().joined(separator: ", "))")
                    .font(AppTypography.metadata).foregroundStyle(AppPalette.warning)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Anstehend

    private var upcomingSection: some View {
        PageSection(String(localized: "Anstehend"), subtitle: String(localized: "Nächste 30 Tage")) {
            VStack(spacing: AppSpacing.s) {
                ForEach(model.upcomingOccurrences.prefix(4)) { occurrence in
                    let commitment = model.commitmentsByID[occurrence.commitmentID]
                    let isIncome = commitment?.direction == .income
                    let isOverdue = model.overdueOccurrenceIDs.contains(occurrence.id)
                    let directionText = isIncome ? String(localized: "Einnahme") : String(localized: "Ausgabe")
                    HStack(spacing: AppSpacing.m) {
                        DateBadge(date: occurrence.scheduledDate)
                        CategoryAvatar(
                            category: commitment?.categoryID.flatMap { model.categoriesByID[$0] },
                            isPlannedIncome: isIncome,
                            size: 26
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(commitment?.name ?? String(localized: "Zahlungsplan"))
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(isOverdue ? String(localized: "Überfällig · \(directionText)") : directionText)
                                .font(AppTypography.metadata)
                                .foregroundStyle(isOverdue ? AnyShapeStyle(AppPalette.warning) : AnyShapeStyle(.secondary))
                        }
                        Spacer(minLength: AppSpacing.s)
                        Text("\(isIncome ? "+" : "−")\(money(occurrence.expectedAmount, currency: occurrence.currency))")
                            .font(AppTypography.amount)
                            .monospacedDigit()
                            .foregroundStyle(isIncome && !privacyState.hidesAmounts ? AppPalette.positive : Color.primary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } accessory: {
            if let onShowRecurring {
                SectionLinkButton(String(localized: "Alle"), action: onShowRecurring)
                    .accessibilityLabel("Alle wiederkehrenden Zahlungen anzeigen")
            }
        }
    }

    // MARK: - Kategorien

    private var allocationSection: some View {
        PageSection(
            String(localized: "Größte Ausgaben"),
            subtitle: model.isShowingCurrentMonth
                ? String(localized: "Ausgaben diesen Monat")
                : String(localized: "Ausgaben im \(monthTitle)")
        ) {
            if snapshot.spendingByCategory.isEmpty {
                Text("Noch keine Ausgaben in diesem Monat.").font(.callout).foregroundStyle(.secondary)
            } else {
                let top = Array(snapshot.spendingByCategory.prefix(5))
                let total = snapshot.spendingByCategory.reduce(Decimal(0)) { $0 + $1.amount }
                VStack(spacing: AppSpacing.m) {
                    ForEach(top) { category in
                        let meta = category.categoryID.flatMap { model.categoriesByID[$0] }
                        let color = CategoryColorToken.color(for: meta)
                        let share = SpendingShare.fraction(category.amount, total: total)
                        Button { onOpenCategory(category) } label: {
                            HStack(spacing: AppSpacing.m) {
                                IconTile(systemName: meta?.systemIconName ?? "tag", color: color, size: 30)
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(category.name)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        Spacer(minLength: AppSpacing.s)
                                        Text(amountString(category.amount))
                                            .font(AppTypography.amount)
                                            .monospacedDigit()
                                    }
                                    GeometryReader { proxy in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(AppFill.track)
                                            Capsule().fill(color).frame(width: max(4, proxy.size.width * share))
                                        }
                                    }
                                    .frame(height: 4)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(category.name), \(amountString(category.amount)), \(SpendingShare.percent(category.amount, total: total)) Prozent, Transaktionen anzeigen")
                    }
                }
            }
        }
    }

    // MARK: - Letzte Buchungen

    private var ledgerTile: some View {
        PageSection(String(localized: "Letzte Transaktionen")) {
            if model.recentTransactions.isEmpty {
                Text("Es sind noch keine Transaktionen vorhanden.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.recentTransactions.prefix(7).enumerated()), id: \.element.id) { index, transaction in
                        if index > 0 {
                            Divider().padding(.leading, 48)
                        }
                        ledgerRow(transaction)
                    }
                }
            }
        } accessory: {
            if let onShowAllTransactions {
                SectionLinkButton(String(localized: "Alle"), action: onShowAllTransactions)
                    .accessibilityLabel("Alle Transaktionen")
            }
        }
    }

    private func ledgerRow(_ transaction: Transaction) -> some View {
        Button {
            onOpenTransaction(transaction.id)
        } label: {
            TransactionRowView(transaction: transaction, category: model.category(for: transaction))
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowHighlightButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dashboard.transactionRow")
    }

    // MARK: - Helpers

    /// Ungedeckelter Verbrauch in Prozent (der Balken selbst endet bei 100 %).
    static func percentText(spent: Decimal, limit: Decimal) -> String {
        guard limit > 0 else { return spent > 0 ? "∞" : String(localized: "\(0) %") }
        let ratio = NSDecimalNumber(decimal: spent / limit).doubleValue
        return String(localized: "\(Int((ratio * 100).rounded())) %")
    }

    private func amountString(_ value: Decimal) -> String {
        money(value, currency: model.currency)
    }

    private func money(_ value: Decimal, currency: CurrencyCode) -> String {
        PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacyState)
    }
}

extension SpendingInsight.Kind {
    /// Symbol eines Hinweises unter „Aufgefallen“, auf Mac und iPhone gleich.
    var systemImage: String {
        switch self {
        case .subscriptionPriceIncrease: "arrow.up.circle"
        case .possibleDuplicate: "doc.on.doc"
        case .unusuallyHigh: "exclamationmark.circle"
        }
    }
}
