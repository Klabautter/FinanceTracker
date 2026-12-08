import Charts
import SwiftUI

struct AnalyticsFilterControls: View {
    @Bindable var model: AnalyticsModel

    var body: some View {
        Picker("Zeitraum", selection: $model.range) {
            ForEach(AnalyticsModel.DateRange.allCases) { range in
                Text(range.title).tag(range)
            }
        }
        .accessibilityLabel("Zeitraum für die Analyse")
        .onChange(of: model.range) { _, _ in
            model.filtersChanged()
        }

        Menu {
            ForEach(model.availableAccounts) { account in
                Button {
                    toggle(&model.filterAccountIDs, account.id)
                    model.filtersChanged()
                } label: {
                    Label(
                        account.name,
                        systemImage: model.filterAccountIDs.contains(account.id) ? "checkmark" : "circle"
                    )
                }
            }
        } label: {
            Label(
                model.filterAccountIDs.isEmpty
                    ? String(localized: "Konten")
                    : String(localized: "Konten (\(model.filterAccountIDs.count))"),
                systemImage: "building.columns"
            )
        }
        .accessibilityLabel("Kontenfilter")
        .accessibilityValue(model.filterAccountIDs.isEmpty ? Text("Alle Konten") : Text("\(model.filterAccountIDs.count) ausgewählt"))

        Menu {
            ForEach(model.parentCategoriesForFilter) { category in
                Button {
                    toggle(&model.filterCategoryIDs, category.id)
                    model.filtersChanged()
                } label: {
                    Label(
                        category.name,
                        systemImage: model.filterCategoryIDs.contains(category.id) ? "checkmark" : "circle"
                    )
                }
            }
        } label: {
            Label(
                model.filterCategoryIDs.isEmpty
                    ? String(localized: "Kategorien")
                    : String(localized: "Kategorien (\(model.filterCategoryIDs.count))"),
                systemImage: "square.grid.2x2"
            )
        }
        .accessibilityLabel("Kategorienfilter")
        .accessibilityValue(model.filterCategoryIDs.isEmpty ? Text("Alle Kategorien") : Text("\(model.filterCategoryIDs.count) ausgewählt"))

        Menu {
            Button("Alle Quellen") {
                model.filterSource = nil
                model.filtersChanged()
            }
            Divider()
            ForEach(TransactionSource.allCases, id: \.self) { source in
                Button {
                    model.filterSource = source
                    model.filtersChanged()
                } label: {
                    Label(source.displayName, systemImage: model.filterSource == source ? "checkmark" : "circle")
                }
            }
        } label: {
            Label(model.filterSource?.displayName ?? String(localized: "Quelle"), systemImage: "tray.and.arrow.down")
        }
        .accessibilityLabel("Quellenfilter")
        .accessibilityValue(model.filterSource?.displayName ?? String(localized: "Alle Quellen"))

        if model.activeFilterCount > 0 || model.range != .last12Months {
            Button {
                model.resetFilters()
            } label: {
                Label("Zurücksetzen", systemImage: "xmark.circle")
            }
        }
    }

    private func toggle(_ set: inout Set<UUID>, _ id: UUID) {
        if set.contains(id) {
            set.remove(id)
        } else {
            set.insert(id)
        }
    }
}

struct AnalyticsView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    private let dependencies: Dependencies
    @State private var model: AnalyticsModel
    /// EINE item-basierte Sheet-Quelle am Wurzel-View (wie
    /// `DashboardView.ActiveSheet`): Mehrere `.sheet` an derselben View
    /// bzw. in `ViewThatFits` doppelt angehängt erzeugen auf macOS leere
    /// Ghost-Sheets (AGENTS.md).
    @State private var activeSheet: AnalyticsSheet?

    @State private var showsPercentages = false
    @Environment(PrivacyPresentationState.self) private var privacyState

    /// WP24: Ausstehende Palette-Route (Kategorie → Analytics-Filter).
    var pendingRoute: Binding<PaletteRoute?>
    /// MacUX-Audit (Redundanz): Querverweis zu Fixkosten & Abos, als
    /// Callback statt NavigationLink (macOS-Detail hat keinen Stack).
    var onOpenRecurring: (() -> Void)?
    /// Monats-Drilldown übernimmt den vollständigen Analysefilter.
    var onShowTransactionsInMonth: ((AnalyticsScope) -> Void)?

    init(
        dependencies: Dependencies,
        pendingRoute: Binding<PaletteRoute?>,
        onOpenRecurring: (() -> Void)? = nil,
        onShowTransactionsInMonth: ((AnalyticsScope) -> Void)? = nil
    ) {
        self.dependencies = dependencies
        _model = State(initialValue: AnalyticsModel(dependencies: dependencies))
        self.pendingRoute = pendingRoute
        self.onOpenRecurring = onOpenRecurring
        self.onShowTransactionsInMonth = onShowTransactionsInMonth
    }

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                    PageHeader(
                        String(localized: "Analyse"),
                        subtitle: model.scope?.summary,
                        eyebrow: String(localized: "Alltag")
                    ) {
                        // Filter direkt in der Kopfzeile: Zeitraum mit einem
                        // Klick wechseln statt über ein Sheet.
                        // Im schmalen Fenster brechen die Filter um, statt
                        // aus dem Fenster zu ragen.
                        // Schmiegt sich an die Filter, damit die Reihe rechts
                        // bündig mit den Karten darunter abschließt.
                        FlowLayout(spacing: AppSpacing.s, hugsContent: true) {
                            AnalyticsFilterControls(model: model)
                        }
                        .controlSize(.regular)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Zeitraum und Filter")
                    }
                    .padding(.horizontal, AppLayout.pageHorizontalPadding)
                    .padding(.top, AppSpacing.xl)
                    .padding(.bottom, AppSpacing.m)
                    .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .workspaceCanvas()
                content
            }
            #else
            content
                .workspaceToolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .filters
                        } label: {
                            // Den Zeitraum zeigt die Leiste auf der Seite schon selbst.
                            Label("Filter", systemImage: model.activeFilterCount > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        }
                    }
                }
            #endif
        }
        .background(AppPalette.canvas)
        .workspaceNavigationTitle(String(localized: "Analyse"))
        .reloadWhenVisible(revision: model.dataRevision) {
            await model.load()
            await consumePendingRoute()
        }
        .onChange(of: pendingRoute.wrappedValue) { _, route in
            // WP24/MacUX-Perf: Deep-Link bei bereits sichtbarem Screen.
            guard route != nil else { return }
            Task { await consumePendingRoute() }
        }
        .sheet(item: $activeSheet) { sheet in
            sheetContent(sheet)
        }
    }

    /// Jeder Fall trägt alle Daten, die sein Sheet braucht: kein `if let`
    /// im Sheet-Inhalt, also nie ein leeres Sheet.
    @ViewBuilder
    private func sheetContent(_ sheet: AnalyticsSheet) -> some View {
        switch sheet {
        case .filters:
            filterSheet
        case .categoryDetail(let detail):
            CategoryDrilldownSheet(
                categoryIDs: detail.categoryIDs,
                categoryName: detail.name,
                dateInterval: detail.interval,
                currency: detail.currency,
                dependencies: dependencies,
                scope: detail.scope
            )
        case .merchantDetail(let name, let scope):
            MerchantDetailSheet(
                merchantName: name,
                scope: scope,
                dependencies: dependencies
            )
            #if os(macOS)
            .frame(width: 560, height: 520)
            #endif
        }
    }

    /// Öffnet die Buchungen einer Kategorie im aktuellen Analysebereich.
    private func openCategoryDetail(_ item: CategoryTotal) {
        guard let scope = model.scope else { return }
        activeSheet = AnalyticsSheet.makeCategoryDetail(
            for: item,
            categoryIDs: model.drilldownCategoryIDs(for: item),
            scope: scope,
            currency: model.currency
        )
    }

    /// Öffnet das Händler-Detail im aktuellen Analysebereich.
    private func openMerchantDetail(_ name: String) {
        guard let scope = model.scope else { return }
        activeSheet = .merchantDetail(name: name, scope: scope)
    }

    private var filterSheet: some View {
        AdaptiveSheet(title: String(localized: "Analyse filtern")) {
            Form {
                Section("Filter") {
                    @Bindable var model = model
                    AnalyticsFilterControls(model: model)
                }
            }
            .financeFormStyle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { activeSheet = nil }
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 320)
        #else
        // Detents nur auf iOS: unter macOS 26 schrumpfen sie das
        // Sheet unter die Fix-Größe (Inhalt schwebt zentriert).
        .presentationDetents([.medium])
        #endif
    }

    /// WP24: Deep-Link-Konsum: Kategorie als Analytics-Filter.
    private func consumePendingRoute() async {
        guard case .category(let categoryID) = pendingRoute.wrappedValue else { return }
        pendingRoute.wrappedValue = nil
        model.filterCategoryIDs = Set([categoryID])
        model.filtersChanged()
    }

    @ViewBuilder
    private func content(for snapshot: AnalyticsSnapshot) -> some View {
        #if os(iOS)
        plainContent(for: snapshot)
        #else
        cardContent(for: snapshot)
        #endif
    }

    private func cardContent(for snapshot: AnalyticsSnapshot) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: AppLayout.sectionSpacing) {
                #if !os(macOS)
                mobileDateRangeBar
                #endif
                CurrencyConversionNotice(
                    snapshot: snapshot,
                    baseCurrency: model.currency,
                    fxSnapshot: model.fxSnapshot,
                    fxIsLoading: model.fxIsLoading
                )
                summaryCards(for: snapshot)
                if !model.displayedMonthlyPoints.isEmpty {
                    PageSection(
                        String(localized: "Cashflow"),
                        subtitle: Self.cashflowSubtitle
                    ) {
                        MonthlyCashflowChart(
                            points: model.displayedMonthlyPoints,
                            currency: model.currency,
                            onMonthTap: { interval in
                                guard let scope = model.scope else { return }
                                onShowTransactionsInMonth?(scope.inMonth(interval))
                            },
                            showsHeading: false
                        )
                    }
                }
                categoryPie
                topMerchantsSection()
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            #if !os(macOS)
            .padding(.top, AppLayout.pageVerticalPadding)
            #endif
            .padding(.bottom, AppSpacing.xl)
            .frame(maxWidth: AppLayout.summaryMaximumWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .workspaceCanvas()
        .syncRefreshable { await model.load() }
    }

    #if os(iOS)
    // MARK: - iPhone: ruhige Seite wie die Übersicht

    private func plainContent(for snapshot: AnalyticsSnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                mobileDateRangeBar
                CurrencyConversionNotice(
                    snapshot: snapshot,
                    baseCurrency: model.currency,
                    fxSnapshot: model.fxSnapshot,
                    fxIsLoading: model.fxIsLoading
                )
                .padding(.top, AppSpacing.m)
                plainHero(for: snapshot)
                    .padding(.top, AppSpacing.xl)
                if !model.displayedMonthlyPoints.isEmpty {
                    VStack(alignment: .leading, spacing: AppSpacing.m) {
                        PlainSectionHeader(String(localized: "Cashflow"))
                        MonthlyCashflowChart(
                            points: model.displayedMonthlyPoints,
                            currency: model.currency,
                            // Ohne Ziel kein Antippen versprechen.
                            onMonthTap: onShowTransactionsInMonth.map { show in
                                { interval in
                                    guard let scope = model.scope else { return }
                                    show(scope.inMonth(interval))
                                }
                            },
                            showsHeading: false
                        )
                    }
                    .padding(.top, AppSpacing.xxl)
                }
                plainCategorySection
                    .padding(.top, AppSpacing.xxl)
                plainMerchantSection
                    .padding(.top, AppSpacing.xxl)
            }
            .padding(.horizontal, AppLayout.pageHorizontalPadding)
            .padding(.top, AppSpacing.s)
            .padding(.bottom, AppSpacing.xl)
        }
        .background(AppPalette.plainCanvas)
        .syncRefreshable { await model.load() }
    }

    /// Eine Zahl (ausgegeben im Zeitraum), darunter Einnahmen und Saldo als Satz.
    private func plainHero(for snapshot: AnalyticsSnapshot) -> some View {
        let spending = snapshot.totalSpending < 0 ? -snapshot.totalSpending : snapshot.totalSpending
        return VStack(alignment: .leading, spacing: 4) {
            Text("Ausgegeben")
                .font(.body)
                .foregroundStyle(.secondary)
            HeroAmountText(value: spending, currency: model.currency)
                .accessibilityIdentifier("analytics-spending-total")
            if let delta = model.spendingDeltaText {
                Text(delta)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            PlainFactStrip(facts: heroFacts(for: snapshot))
                .padding(.top, AppSpacing.m)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Einnahmen grün, Saldo je nach Vorzeichen; Cashback nur, wenn es welchen gibt.
    private func heroFacts(for snapshot: AnalyticsSnapshot) -> [PlainFact] {
        let hidden = privacyState.hidesAmounts
        var facts = [
            PlainFact(
                label: String(localized: "Einnahmen"),
                value: signedWhole(snapshot.totalIncome),
                tint: hidden || snapshot.totalIncome == 0 ? .primary : AppPalette.positive,
                accessibilityValue: accessibleAmount(snapshot.totalIncome)
            ),
            PlainFact(
                label: String(localized: "Saldo"),
                value: signedWhole(snapshot.netCashflow),
                tint: hidden || snapshot.netCashflow == 0 ? .primary : (snapshot.netCashflow < 0 ? AppPalette.critical : AppPalette.positive),
                accessibilityValue: accessibleAmount(snapshot.netCashflow)
            )
        ]
        if !snapshot.cashbackTotals.isEmpty {
            let cashback = snapshot.cashbackTotals
                .map { PrivacyAwareMoney.wholeString($0.amount, currency: $0.currency, privacy: privacyState) }
                .joined(separator: " · ")
            facts.append(PlainFact(label: String(localized: "Cashback"), value: cashback))
        }
        return facts
    }

    private func signedWhole(_ value: Decimal) -> String {
        let magnitude = value < 0 ? -value : value
        let text = PrivacyAwareMoney.wholeString(magnitude, currency: model.currency, privacy: privacyState)
        guard !privacyState.hidesAmounts, magnitude != 0 else { return text }
        return (value < 0 ? MoneyFormatter.minusSign : "+") + text
    }

    private var plainCategorySection: some View {
        let items = model.categoryPieItems
        let colors = pastelColors(for: items)
        let total = categoryTotal
        return VStack(alignment: .leading, spacing: AppSpacing.m) {
            PlainSectionHeader(String(localized: "Ausgaben nach Kategorie")) {
                if !items.isEmpty {
                    Button(showsPercentages ? model.currency.rawValue : "%") {
                        withAnimation(.snappy) { showsPercentages.toggle() }
                    }
                    .accessibilityLabel("Kategorie-Werte anzeigen")
                    .accessibilityValue(showsPercentages ? Text("Anteil in Prozent") : Text("Betrag in \(model.currency.rawValue)"))
                }
            }
            if items.isEmpty {
                Text("Keine Ausgaben")
                    .font(.body)
                    .foregroundStyle(.secondary)
            } else {
                CategoryShareBar(slices: items.enumerated().map { index, item in
                    CategoryPieSlice(id: item.id, name: item.name, amount: item.amount, color: colors[index])
                })
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        Button {
                            openCategoryDetail(item)
                        } label: {
                            HStack(spacing: AppSpacing.s) {
                                Circle().fill(colors[index]).frame(width: 10, height: 10)
                                Text(item.name)
                                    .font(AppTypography.rowTitle)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: AppSpacing.s)
                                Text(showsPercentages ? percentText(item.amount, total: total) : wholeAmount(item.amount))
                                    .amountStyle()
                                    .foregroundStyle(.primary)
                                    .contentTransition(.numericText())
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(categoryAccessibilityLabel(item, rank: index + 1, total: total))
                        .accessibilityHint("Öffnet die Buchungen dieser Kategorie")
                    }
                }
                Text("Netto nach Erstattungen und Cashback")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Dieselbe Farbe wie überall sonst: die der Kategorie; „Ohne
    /// Kategorie“ und „Weitere“ grau.
    private func pastelColors(for items: [CategoryTotal]) -> [Color] {
        items.map { item in
            guard !item.isRemainder, let id = item.categoryID else { return CategoryColorToken.gray.pastel }
            return CategoryColorToken.areaColor(for: model.availableCategories.first { $0.id == id })
        }
    }

    private var plainMerchantSection: some View {
        let merchants = model.topMerchants
        return VStack(alignment: .leading, spacing: AppSpacing.xs) {
            PlainSectionHeader(String(localized: "Top-Händler"))
            if merchants.isEmpty {
                Text("In diesem Zeitraum gab es keine Ausgaben.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(merchants) { merchant in
                    Button {
                        openMerchantDetail(merchant.name)
                    } label: {
                        HStack(spacing: AppSpacing.m) {
                            InitialMark(name: merchant.name, color: merchant.categoryID.flatMap { id in
                                model.availableCategories.first { $0.id == id }?.colorToken.pastel
                            })
                            Text(merchant.name)
                                .font(AppTypography.rowTitle)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: AppSpacing.s)
                            Text(wholeAmount(merchant.amount))
                                .amountStyle()
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Händler \(merchant.name), \(PrivacyAwareMoney.accessibilityLabel(merchant.amount, currency: model.currency, privacy: privacyState)), Detail öffnen")
                }
            }
        }
    }

    private func wholeAmount(_ amount: Decimal) -> String {
        PrivacyAwareMoney.wholeString(amount, currency: model.currency, privacy: privacyState)
    }
    #endif

    private static var cashflowSubtitle: String {
        #if os(macOS)
        String(localized: "Monat anklicken für Details")
        #else
        String(localized: "Monat antippen für Details")
        #endif
    }

    #if !os(macOS)
    /// Vier Zeiträume passen als Segmente vollständig in die Breite; eine
    /// scrollende Chip-Reihe schnitt die äußeren Einträge ab.
    private var mobileDateRangeBar: some View {
        Picker("Zeitraum", selection: Binding(
            get: { model.range },
            set: { range in
                model.range = range
                model.filtersChanged()
            }
        )) {
            ForEach(AnalyticsModel.DateRange.allCases) { range in
                Text(Self.shortTitle(range))
                    .accessibilityLabel(range.title)
                    .tag(range)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Zeitraum für die Analyse")
    }

    private static func shortTitle(_ range: AnalyticsModel.DateRange) -> String {
        switch range {
        case .last3Months: String(localized: "3 Mon.", comment: "Analyse-Zeitraum, kurz: letzte 3 Monate")
        case .last6Months: String(localized: "6 Mon.", comment: "Analyse-Zeitraum, kurz: letzte 6 Monate")
        case .last12Months: String(localized: "12 Mon.", comment: "Analyse-Zeitraum, kurz: letzte 12 Monate")
        case .thisYear: String(localized: "Dieses Jahr", comment: "Analyse-Zeitraum, kurz: laufendes Jahr")
        }
    }
    #endif

    private var content: some View {
        Group {
            // AGENTS #37: eine Regel für Spinner, Fehlerseite, leer, Inhalt.
            switch ScreenState(load: model.loadState, hasContent: model.snapshot != nil) {
            case .loading:
                LoadingStateView(label: String(localized: "Analyse für den gewählten Bereich laden…"))
            case .failed(let errorMessage):
                ErrorStateView(message: errorMessage) {
                    Task { await model.load() }
                }
            case .empty:
                EmptyStateView(
                    title: String(localized: "Keine Daten"),
                    message: String(localized: "Sobald Transaktionen vorhanden sind, erscheint hier deine Analyse."),
                    systemImage: "chart.pie"
                )
                .accessibilityIdentifier("screen-ready-analytics")
            case .content:
                if let snapshot = model.snapshot, snapshot.transactionCount > 0 {
                    content(for: snapshot)
                        .accessibilityIdentifier("screen-ready-analytics")
                } else {
                    noTransactionsInScope
                        .accessibilityIdentifier("screen-ready-analytics")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            // Neuladen fehlgeschlagen, alte Zahlen bleiben stehen: Hinweis
            // mit Wiederholen statt Fehlerseite über den Daten (wie Übersicht).
            if model.snapshot != nil, let failure = model.loadState.failureMessage {
                HStack(spacing: AppSpacing.m) {
                    InlineNotice(message: failure, tone: .warning)
                    Button("Erneut laden") { Task { await model.load() } }
                        .accessibilityIdentifier("analytics-reload")
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.top, AppSpacing.m)
            }
        }
    }

    #if os(iOS)
    /// iPhone: Der Zeitraum bleibt auch ohne Treffer umschaltbar.
    private var noTransactionsInScope: some View {
        VStack(alignment: .leading, spacing: 0) {
            mobileDateRangeBar
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.top, AppSpacing.s)
            EmptyStateView(
                title: String(localized: "Keine Transaktionen im Zeitraum"),
                message: model.activeFilterCount > 0
                    ? String(localized: "Zu diesen Filtern gibt es keine Buchungen.")
                    : String(localized: "Wähle einen anderen Zeitraum oder füge Daten hinzu."),
                systemImage: "chart.pie.fill"
            ) {
                if model.activeFilterCount > 0 {
                    Button { model.resetFilters() } label: {
                        PlainLinkLabel(title: String(localized: "Filter zurücksetzen"))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
    #else
    private var noTransactionsInScope: some View {
        EmptyStateView(
            title: String(localized: "Keine Transaktionen im Zeitraum"),
            message: model.activeFilterCount > 0
                ? String(localized: "Zu diesen Filtern gibt es keine Buchungen.")
                : String(localized: "Passe „Zeitraum & Filter“ an oder importiere Daten."),
            systemImage: "chart.pie.fill"
        ) {
            if model.activeFilterCount > 0 {
                Button("Filter zurücksetzen") { model.resetFilters() }
                    .primaryActionStyle()
            }
            Button("Zeitraum & Filter") { activeSheet = .filters }
                .secondaryActionStyle()
        }
    }
    #endif

    /// Kompakte Kennzahl-Zeile (Roadmap #93) statt drei gleichwertiger Cards.
    private func summaryCards(for snapshot: AnalyticsSnapshot) -> some View {
        MetricStrip(metrics: summaryMetrics(for: snapshot))
    }

    private func summaryMetrics(for snapshot: AnalyticsSnapshot) -> [MetricStripItem] {
        var metrics = baseSummaryMetrics(for: snapshot)
        // Cashback steht als eigene Kennzahl daneben, er ist in keiner der
        // drei Summen verrechnet. iPhone: nur, wenn es welchen gibt.
        #if os(iOS)
        guard !snapshot.cashbackTotals.isEmpty else { return metrics }
        #endif
        metrics.append(CashbackPresentation.metric(snapshot.cashbackTotals, baseCurrency: model.currency, privacy: privacyState))
        return metrics
    }

    private func baseSummaryMetrics(for snapshot: AnalyticsSnapshot) -> [MetricStripItem] {
        [
            MetricStripItem(label: String(localized: "Einnahmen"), value: PrivacyAwareMoney.signedTotal(snapshot.totalIncome, kind: .income, currency: model.currency, privacy: privacyState), tone: snapshot.totalIncome == 0 ? .neutral : .positive, accessibilityValue: accessibleAmount(snapshot.totalIncome)),
            MetricStripItem(label: String(localized: "Ausgaben"), value: PrivacyAwareMoney.signedTotal(snapshot.totalSpending, kind: .expense, currency: model.currency, privacy: privacyState), caption: model.spendingDeltaText ?? String(localized: "netto nach Erstattungen"), tone: Self.spendingTone(snapshot.totalSpending), accessibilityValue: accessibleAmount(snapshot.totalSpending)),
            MetricStripItem(label: String(localized: "Saldo"), value: PrivacyAwareMoney.signedTotal(snapshot.netCashflow, kind: .balance, currency: model.currency, privacy: privacyState), tone: snapshot.netCashflow < 0 ? .critical : (snapshot.netCashflow == 0 ? .neutral : .positive), accessibilityValue: accessibleAmount(snapshot.netCashflow))
        ]
    }

    /// Ausgaben sind der Normalfall und auf dem iPhone nicht rot; das
    /// Vorzeichen sagt genug.
    private static func spendingTone(_ spending: Decimal) -> AppTone {
        #if os(iOS)
        .neutral
        #else
        spending == 0 ? .neutral : .critical
        #endif
    }

    private var categoryPie: some View {
        PageSection(
            String(localized: "Ausgaben nach Kategorie"),
            subtitle: String(localized: "Netto nach Erstattungen und Cashback")
        ) {
            categoryPieContent
        } accessory: {
                // Roadmap #89: €/%-Toggle
                Picker("Anzeige", selection: $showsPercentages) {
                    Text(model.currency.rawValue).tag(false)
                    Text("%").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                #if os(macOS)
                .frame(width: 140)
                #else
                .frame(width: 96)
                #endif
                .accessibilityLabel("Kategorie-Werte anzeigen")
                .accessibilityValue(showsPercentages ? Text("Anteil in Prozent") : Text("Betrag in \(model.currency.rawValue)"))
        }
    }

    @ViewBuilder
    private var categoryPieContent: some View {
            if model.categoryPieItems.isEmpty {
                EmptyStateView(
                    title: String(localized: "Keine Ausgaben"),
                    message: "",
                    systemImage: "chart.pie"
                )
                .frame(height: 200)
            } else {
                #if os(iOS)
                // iPhone: ein einziger Anteilsbalken wie bei Apple Card statt
                // eines Donuts mit zehn Farben; die Liste darunter bleibt ruhig.
                VStack(alignment: .leading, spacing: AppSpacing.l) {
                    CategoryShareBar(slices: model.categoryPieItems.map { item in
                        CategoryPieSlice(id: item.id, name: item.name, amount: item.amount, color: categoryColor(for: item))
                    })
                    categoryRanking
                }
                #else
                // Produkt-Wunsch 29.08.2026: Donut-Pie mit Hover-Tooltip
                // (exakter Betrag + Anteil) neben der Rangliste.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: AppSpacing.xl) {
                        pie
                        categoryRanking
                    }
                    VStack(alignment: .leading, spacing: AppSpacing.l) {
                        pie
                            .frame(maxWidth: .infinity)
                        categoryRanking
                    }
                }
                #endif
            }
    }

    private var pie: some View {
        CategoryPieChart(
            slices: model.categoryPieItems.map { item in
                CategoryPieSlice(
                    id: item.id,
                    name: item.name,
                    amount: item.amount,
                    color: categoryColor(for: item)
                )
            },
            currency: model.currency
        )
        .frame(width: 220, height: 220)

    }

    private var categoryTotal: Decimal {
        model.categoryPieItems.reduce(into: Decimal(0)) { $0 += $1.amount }
    }

    private var categoryRanking: some View {
        let total = categoryTotal
        let maximum = model.categoryPieItems.map(\.amount).max() ?? 0
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.categoryPieItems.enumerated()), id: \.element.id) { index, item in
                Button {
                    openCategoryDetail(item)
                } label: {
                  VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: AppSpacing.s) {
                        IconTile(systemName: categoryIcon(for: item), color: categoryColor(for: item), size: 26)
                        Text(item.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(showsPercentages ? percentText(item.amount, total: total) : amountText(item.amount))
                            .font(AppTypography.amount.monospacedDigit())
                            .frame(minWidth: 92, alignment: .trailing)
                    }

                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.07))
                            Capsule()
                                .fill(rankingBarColor(for: item))
                                .frame(width: max(4, proxy.size.width * ratio(item.amount, maximum: maximum)))
                        }
                    }
                    .frame(height: 4)
                    .padding(.leading, 34)
                    .accessibilityHidden(true)
                }
                  .padding(.vertical, 8)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Kein `.accessibilityElement(children: .ignore)`: Das ersetzt
                // den Button durch ein rollenloses Element ohne Auslöse-Aktion.
                .accessibilityLabel(categoryAccessibilityLabel(item, rank: index + 1, total: total))
                .accessibilityHint("Öffnet die Buchungen dieser Kategorie")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Balken der Rangliste: auf dem iPhone einfarbig (die Kategorienfarbe
    /// steht schon im Symbol und im Anteilsbalken).
    private func rankingBarColor(for item: CategoryTotal) -> Color {
        #if os(iOS)
        AppPalette.brand.opacity(0.55)
        #else
        categoryColor(for: item)
        #endif
    }

    private func categoryColor(for item: CategoryTotal) -> Color {
        guard let categoryID = item.categoryID,
              let category = model.availableCategories.first(where: { $0.id == categoryID }) else {
            return .gray
        }
        return category.colorToken.color
    }

    private func categoryIcon(for item: CategoryTotal) -> String {
        if item.isRemainder { return "square.grid.2x2" }
        guard let categoryID = item.categoryID,
              let category = model.availableCategories.first(where: { $0.id == categoryID }) else {
            return "questionmark"
        }
        return category.systemIconName
    }

    private func ratio(_ amount: Decimal, maximum: Decimal) -> Double {
        guard maximum > 0 else { return 0 }
        return NSDecimalNumber(decimal: amount / maximum).doubleValue
    }

    private func categoryAccessibilityLabel(_ item: CategoryTotal, rank: Int, total: Decimal) -> String {
        let value = showsPercentages
            ? percentText(item.amount, total: total)
            : PrivacyAwareMoney.accessibilityLabel(item.amount, currency: model.currency, privacy: privacyState)
        return String(localized: "Rang \(rank), \(item.name), \(value)")
    }

    private func percentText(_ amount: Decimal, total: Decimal) -> String {
        guard total > 0 else { return "0 %" }
        let percent = NSDecimalNumber(decimal: (amount / total) * Decimal(100)).rounding(accordingToBehavior:
            NSDecimalNumberHandler(roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false)
        ).intValue
        return "\(percent) %"
    }

    /// Roadmap #90: Merchant-Klick öffnet das Merchant-Detail.
    private func topMerchantsSection() -> some View {
        PageSection(
            String(localized: "Top-Händler")
        ) {
            let merchants = model.topMerchants
            if merchants.isEmpty {
                EmptyStateView(
                    title: String(localized: "Keine Händler"),
                    message: String(localized: "In diesem Zeitraum gab es keine Ausgaben."),
                    systemImage: "cart"
                )
                .frame(height: 120)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(merchants.enumerated()), id: \.element.id) { index, merchant in
                        Button {
                            openMerchantDetail(merchant.name)
                        } label: {
                            HStack(spacing: AppSpacing.m) {
                                #if os(iOS)
                                // iPhone: Händler-Monogramm wie in den Listen;
                                // die Reihenfolge zeigt schon den Rang.
                                MerchantAvatar(merchantName: merchant.name, categorySymbol: nil, size: 30)
                                #else
                                Text("\(index + 1)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(Color.primary.opacity(0.06)))
                                #endif
                                Text(merchant.name)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(amountText(merchant.amount))
                                    .font(AppTypography.amount)
                                    .monospacedDigit()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 7)
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowHighlightButtonStyle())
                        .accessibilityLabel("Händler \(merchant.name), \(PrivacyAwareMoney.accessibilityLabel(merchant.amount, currency: model.currency, privacy: privacyState)), Detail öffnen")
                    }
                }
            }
        }
    }

    private func amountText(_ amount: Decimal) -> String {
        return PrivacyAwareMoney.decimalString(amount, currency: model.currency, privacy: privacyState)
    }

    private func accessibleAmount(_ amount: Decimal) -> String {
        PrivacyAwareMoney.accessibilityLabel(amount, currency: model.currency, privacy: privacyState)
    }
}

/// Alle Sheets der Analyse als EINE item-basierte Quelle. Jeder Fall
/// trägt beim Antippen erfasste Daten (Kategorien, Zeitraum, Bereich,
/// Händler); der Sheet-Inhalt braucht kein `if let` und ist nie leer.
enum AnalyticsSheet: Identifiable, Hashable {
    case filters
    case categoryDetail(AnalyticsCategoryDetail)
    case merchantDetail(name: String, scope: AnalyticsScope)

    var id: String {
        switch self {
        case .filters: "filters"
        case .categoryDetail(let detail): "category-\(detail.itemID)"
        case .merchantDetail(let name, _): "merchant-\(name)"
        }
    }

    /// Kategorie-Drilldown nur mit festem Zeitraum; ohne gibt es kein Sheet
    /// (statt eines leeren).
    static func makeCategoryDetail(
        for item: CategoryTotal,
        categoryIDs: [UUID?],
        scope: AnalyticsScope,
        currency: CurrencyCode
    ) -> AnalyticsSheet? {
        guard let interval = scope.query.dateInterval else { return nil }
        return .categoryDetail(AnalyticsCategoryDetail(
            itemID: item.id,
            categoryIDs: categoryIDs,
            name: item.name,
            interval: interval,
            currency: currency,
            scope: scope
        ))
    }
}

/// Daten des Kategorie-Drilldowns, beim Antippen festgehalten.
struct AnalyticsCategoryDetail: Hashable {
    let itemID: String
    let categoryIDs: [UUID?]
    let name: String
    let interval: DateInterval
    let currency: CurrencyCode
    let scope: AnalyticsScope
}
