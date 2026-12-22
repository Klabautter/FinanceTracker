import SwiftUI

/// Listen-Vorzeichen für beide Drilldowns; nur Basisbeträge fließen in Summen ein.
struct DrilldownRowAmounts: Equatable, Sendable {
    let baseAmount: Money
    let originalAmount: Money?
}

/// WP12 (§88-95): Kategorie-Drilldown: ID-basiert (Namen sind kein
/// stabiler Identifier), rekursive Descendants, scoped Query mit
/// Pagination statt Full-History-Load und sichtbarem Fehler-State.
struct CategoryDrilldownSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    let categoryName: String
    let dateInterval: DateInterval
    let currency: CurrencyCode
    @Environment(\.dismiss) private var dismiss

    private let dependencies: Dependencies
    @State private var selectedTransaction: Transaction?
    @Environment(PrivacyPresentationState.self) private var privacyState
    @State private var model: CategoryDrilldownModel

    /// Eine einzelne Kategorie (`nil` = „Ohne Kategorie“).
    init(
        categoryID: UUID?,
        categoryName: String,
        dateInterval: DateInterval,
        currency: CurrencyCode,
        dependencies: Dependencies,
        scope: AnalyticsScope? = nil
    ) {
        self.init(
            categoryIDs: [categoryID],
            categoryName: categoryName,
            dateInterval: dateInterval,
            currency: currency,
            dependencies: dependencies,
            scope: scope
        )
    }

    /// Mehrere Kategorien auf einmal, etwa der Sammelposten „Weitere
    /// Kategorien“. `nil` in der Liste steht für „Ohne Kategorie“ und wird
    /// nur dann gezeigt, wenn es ausdrücklich dazugehört.
    init(
        categoryIDs: [UUID?],
        categoryName: String,
        dateInterval: DateInterval,
        currency: CurrencyCode,
        dependencies: Dependencies,
        scope: AnalyticsScope? = nil,
        kind: CategoryDrilldownModel.Kind = .categories,
        converter: CurrencyConverter? = nil
    ) {
        self.dependencies = dependencies
        self.categoryName = categoryName
        self.dateInterval = dateInterval
        self.currency = currency
        _model = State(initialValue: CategoryDrilldownModel(
            categoryIDs: categoryIDs,
            dateInterval: dateInterval,
            currency: currency,
            dependencies: dependencies,
            scope: scope, kind: kind, converter: converter
        ))
    }

    var body: some View {
        AdaptiveSheet(title: categoryName) {
            Group {
                switch ScreenState(load: model.loadState, hasContent: !model.transactions.isEmpty) {
                case .loading:
                    LoadingStateView()
                case .failed(let errorMessage):
                    ErrorStateView(message: errorMessage) {
                        Task { await model.load() }
                    }
                case .empty:
                    EmptyStateView(
                        title: String(localized: "Keine Transaktionen"),
                        message: model.kind == .cashflow ? String(localized: "Keine Transaktionen, die zum Saldo beitragen.") : String(localized: "Für „\(categoryName)“ wurden im ausgewählten Zeitraum keine Ausgaben gefunden."),
                        systemImage: "tray"
                    )
                case .content:
                    transactionList
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                        .accessibilityIdentifier("drilldown-done")
                }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
        .task(id: model.dataRevision) { await model.reloadIfNeeded() }
        .sheet(item: $selectedTransaction) { transaction in
            // Hosts pass the live composition through their capability existential.
            if let appDependencies = dependencies as? AppDependencies {
                TransactionDetailSheet(transactionID: transaction.id, dependencies: appDependencies)
            } else {
                EmptyStateView(
                    title: String(localized: "Transaktionsdetails"),
                    message: String(localized: "Transaktionsdetails sind in dieser Vorschau nicht verfügbar."),
                    systemImage: "doc.text.magnifyingglass"
                )
            }
        }
    }

    @ViewBuilder
    private var transactionList: some View {
        #if os(iOS)
        if let scope = model.scope {
            List {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    Text(scope.compactSummary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("analytics-bookings-scope")
                    ForEach(model.totals, id: \.currency) { total in
                        PlainAdaptiveRow {
                            Text(model.canLoadMore ? "Geladene Summe" : (model.kind == .cashflow ? "Saldo" : "Summe"))
                        } trailing: {
                            Text(PrivacyAwareMoney.signed(total, privacy: privacyState)).monospacedDigit()
                        }
                        .font(.headline)
                    }
                }
                .padding(.bottom, AppSpacing.s)
                .plainListRow()
                transactionRows
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(AppPalette.plainCanvas)
        } else {
            transactionForm
        }
        #else
        transactionForm
        #endif
    }

    private var transactionForm: some View {
        Form {
            Section {
                LabeledContent("Geladene Transaktionen", value: "\(model.transactions.count)")
                ForEach(model.totals, id: \.currency) { total in
                    LabeledContent("Summe") {
                        Text(PrivacyAwareMoney.string(total, privacy: privacyState)).monospacedDigit()
                    }
                }
            }
            .untitledSection()
            transactionRows
        }
        .financeFormStyle()
    }

    @ViewBuilder
    private var transactionRows: some View {
        ForEach(model.transactions) { txn in
            Button {
                selectedTransaction = txn
            } label: {
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    transactionLabel(txn)
                    if let original = model.rowAmounts(for: txn)?.originalAmount {
                        Text(PrivacyAwareMoney.signed(original, privacy: privacyState))
                            .font(AppTypography.metadata.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(original, privacy: privacyState, signed: true))
                    }
                    if model.hasSplitPortion(txn.id) {
                        Text("Kategorieanteil der aufgeteilten Transaktion")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("drilldown-row-\(txn.id)")
        }
        if model.canLoadMore {
            Button {
                Task { await model.loadNextPage() }
            } label: {
                if model.isLoadingPage {
                    LoadingIndicator()
                } else {
                    Text("Weitere laden")
                }
            }
            .disabled(model.isLoadingPage)
        }
        // Neuladen fehlgeschlagen: Die alten Zeilen bleiben stehen.
        if let failure = model.loadState.failureMessage {
            InlineNotice(message: failure, tone: .warning)
            Button("Erneut versuchen") { Task { await model.load() } }
        }
        if let actionError = model.actionError {
            InlineNotice(message: actionError, tone: .warning)
        }
    }

    @ViewBuilder
    private func transactionLabel(_ transaction: Transaction) -> some View {
        let displayed = model.displayTransaction(for: transaction)
        #if os(iOS)
        if model.scope != nil {
            let category = model.categoryForRow(transaction)
            let date = AppDateFormatter.relativeShortDay(transaction.displayDate)
            let detail = [date, model.kind == .cashflow ? category?.name : nil].compactMap { $0 }.joined(separator: " · ")
            TransactionRowView(transaction: displayed, category: category, detail: .text(detail), showsDate: false)
        } else {
            TransactionRowView(transaction: displayed, category: nil, detail: .description, markCategory: model.category)
        }
        #else
        TransactionRowView(transaction: displayed, category: nil, detail: .description, markCategory: model.category)
        #endif
    }
}

@MainActor
@Observable
final class CategoryDrilldownModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    /// Gewählte Kategorien wie übergeben (`nil` = „Ohne Kategorie“).
    let requestedCategoryIDs: [UUID?]
    private let dateInterval: DateInterval
    private let currency: CurrencyCode
    private let dependencies: Dependencies
    private let effectiveTransactionResolver = EffectiveTransactionResolver()
    private var calculator: AnalyticsCalculator?
    private let pageSize: Int
    enum Kind { case categories, cashflow }
    let kind: Kind
    let scope: AnalyticsScope?
    private let fixedConverter: CurrencyConverter?
    /// Aufgelöste Auswahl inklusive aller Unterkategorien.
    private(set) var selectedCategoryIDs: Set<UUID?> = []
    /// Die gezeigte Kategorie, für die Farbe der Zeilen.
    private(set) var category: Category?
    private var categoriesByID: [UUID: Category] = [:]

    func categoryForRow(_ transaction: Transaction) -> Category? {
        if kind == .categories { return category }
        guard !hasSplitPortion(transaction.id), let id = transaction.categoryID else { return nil }
        return categoriesByID[id]
    }

    /// Geladene Zeilen samt Beträgen; wird immer als Ganzes ersetzt, damit
    /// beim Neuladen nie eine leere oder halbe Liste erscheint.
    private struct LoadedRows {
        var transactions: [Transaction] = []
        var splitPortions: [UUID: Money] = [:]
        var displayAmounts: [UUID: DrilldownRowAmounts] = [:]
        var rawOffset = 0
        var canLoadMore = false
    }

    private var rows = LoadedRows()
    var transactions: [Transaction] { rows.transactions }
    var canLoadMore: Bool { rows.canLoadMore }

    /// Datenstand der gezeigten Zeilen (`nil` = noch nie geladen).
    @ObservationIgnored private var loadedRevision: Int?
    /// Nur der jüngste Ladevorgang darf schreiben.
    @ObservationIgnored private var loadGeneration = 0
    var dataRevision: Int { dependencies.changeTracker.revision }

    func rowAmounts(for transaction: Transaction) -> DrilldownRowAmounts? {
        rows.displayAmounts[transaction.id]
    }

    func hasSplitPortion(_ id: UUID) -> Bool { rows.splitPortions[id] != nil }

    func displayTransaction(for transaction: Transaction) -> Transaction {
        guard let portion = rows.displayAmounts[transaction.id] else { return transaction }
        var displayed = transaction
        displayed.amount = portion.baseAmount
        return displayed
    }

    /// Basiswährungs-Beiträge wie die Kategoriekarte, mit Listen-Vorzeichen:
    /// Der Betrag der Summe ist der Netto-Wert der Karte, negativ = Ausgabe.
    var totals: [Money] {
        TransactionDaySection.totals(of: transactions.map { displayTransaction(for: $0) })
    }

    /// Beginnt ladend (AGENTS #37); ein Fehler beim Nachladen ist eine
    /// Aktion und steht in `actionError`.
    private(set) var loadState: LoadState = .loading
    private(set) var actionError: String?
    private(set) var isLoadingPage = false
    var isLoading: Bool { loadState.isLoading }

    convenience init(
        categoryID: UUID?,
        dateInterval: DateInterval,
        currency: CurrencyCode,
        dependencies: Dependencies,
        pageSize: Int = 300,
        scope: AnalyticsScope? = nil
    ) {
        self.init(
            categoryIDs: [categoryID],
            dateInterval: dateInterval,
            currency: currency,
            dependencies: dependencies,
            pageSize: pageSize,
            scope: scope
        )
    }

    init(
        categoryIDs: [UUID?],
        dateInterval: DateInterval,
        currency: CurrencyCode,
        dependencies: Dependencies,
        pageSize: Int = 300,
        scope: AnalyticsScope? = nil,
        kind: Kind = .categories,
        converter: CurrencyConverter? = nil
    ) {
        self.kind = kind
        self.fixedConverter = converter
        self.requestedCategoryIDs = categoryIDs
        self.dateInterval = dateInterval
        self.currency = currency
        self.dependencies = dependencies
        self.pageSize = pageSize
        self.scope = scope
    }

    /// Lädt beim ersten Anzeigen und nach einer Datenänderung; eine nur
    /// angesehene Buchung lässt Liste und Position unverändert.
    func reloadIfNeeded() async {
        guard loadedRevision != dataRevision else { return }
        await load()
    }

    /// Vorhandene Zeilen bleiben bis zum Austausch stehen (AGENTS #37).
    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        let revision = dataRevision
        loadState = .loading
        actionError = nil
        var failure: String?
        defer {
            if generation == loadGeneration {
                loadState = failure.map { .failed($0) } ?? .loaded
            }
        }

        do {
            let categories = try await dependencies.categoryRepository.categories()
            guard generation == loadGeneration else { return }
            if kind == .cashflow {
                categoriesByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
            }
            // Farbe nur bei genau einer echten Kategorie; ein Sammelposten
            // bleibt neutral.
            if requestedCategoryIDs.count == 1, let only = requestedCategoryIDs.first, let id = only {
                category = categories.first { $0.id == id }
            } else {
                category = nil
            }
            selectedCategoryIDs = Self.resolvedCategoryIDs(requestedCategoryIDs, in: categories)
            let converter: CurrencyConverter
            if let fixedConverter {
                converter = fixedConverter
            } else {
                converter = await dependencies.fxRateProvider.converter()
            }
            let calculator = AnalyticsCalculator(baseCurrency: currency, converter: converter)
            // Mindestens so weit laden wie zuvor, sonst ginge die Position
            // nach „Weitere laden“ verloren.
            let previousOffset = rows.rawOffset
            var loaded = LoadedRows()
            repeat {
                loaded = try await appendingPagesUntilVisible(to: loaded, using: calculator)
            } while loaded.canLoadMore && loaded.rawOffset < previousOffset
            guard generation == loadGeneration else { return }
            self.calculator = calculator
            rows = loaded
            loadedRevision = revision
        } catch {
            failure = String(localized: "Transaktionen konnten nicht geladen werden.")
        }
    }

    func loadNextPage() async {
        guard canLoadMore, !isLoadingPage, !isLoading, let calculator else { return }
        isLoadingPage = true
        defer { isLoadingPage = false }
        let generation = loadGeneration
        do {
            let loaded = try await appendingPagesUntilVisible(to: rows, using: calculator)
            // Inzwischen neu geladen: Diese Seite gehört zum alten Stand.
            guard generation == loadGeneration else { return }
            rows = loaded
        } catch {
            guard generation == loadGeneration else { return }
            actionError = String(localized: "Weitere Transaktionen konnten nicht geladen werden.")
        }
    }

    /// Gleiche Listen-Vorzeichen für Kategorie und Saldo, auch in Originalwährung.
    private func displayedAmounts(
        using calculator: AnalyticsCalculator,
        transactions: [Transaction],
        splits: [TransactionSplitLine]
    ) -> [UUID: Money] {
        switch kind {
        case .categories:
            let rows = calculator.spendingRowsContributing(
                to: selectedCategoryIDs, transactions: transactions, splitLines: splits
            )
            return Dictionary(uniqueKeysWithValues: rows.map {
                ($0.id, Money(amount: -$0.amount.amount, currency: $0.amount.currency))
            })
        case .cashflow:
            let rows = calculator.cashflowRows(
                transactions: transactions, splitLines: splits, categoryIDs: scope?.query.categoryIDs ?? []
            )
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.amount) })
        }
    }

    private func appendingPagesUntilVisible(
        to existing: LoadedRows,
        using calculator: AnalyticsCalculator
    ) async throws -> LoadedRows {
        var loaded = existing
        repeat {
            var query = scope?.query ?? TransactionQuery()
            // Kategorie wird nach effektiven Fakten und Splits ausgewertet.
            query.categoryIDs = []
            query.dateInterval = dateInterval

            let page = try await dependencies.transactionRepository.transactionPage(
                matching: query,
                sort: .dateDescending,
                offset: loaded.rawOffset,
                limit: pageSize
            )
            let annotations = try await dependencies.transactionAnnotationRepository.annotations(
                transactionIDs: Set(page.transactions.map(\.id))
            )
            let effective = effectiveTransactionResolver.applying(
                annotations: annotations,
                to: page.transactions
            )
            let splits = try await dependencies.transactionSplitRepository.splitLines(
                parentTransactionIDs: Set(effective.map(\.id))
            )
            let amounts = displayedAmounts(using: calculator, transactions: effective, splits: splits)
            var originals: [UUID: Money] = [:]
            for (originalCurrency, group) in Dictionary(grouping: effective, by: \.amount.currency)
                where originalCurrency != currency {
                let originalAmounts = displayedAmounts(
                    using: AnalyticsCalculator(baseCurrency: originalCurrency), transactions: group, splits: splits
                )
                originals.merge(originalAmounts) { existing, _ in existing }
            }
            let visible = effective.filter { amounts[$0.id] != nil }
            let projectsSplits = kind == .categories || scope?.query.categoryIDs.isEmpty == false
            let splitIDs = Set(splits.map(\.parentTransactionID))
            for (id, amount) in amounts {
                loaded.displayAmounts[id] = DrilldownRowAmounts(baseAmount: amount, originalAmount: originals[id])
                if projectsSplits && splitIDs.contains(id) { loaded.splitPortions[id] = amount }
            }
            loaded.rawOffset += page.transactions.count
            loaded.canLoadMore = page.hasMore
            loaded.transactions.append(contentsOf: visible)
        } while loaded.transactions.count == existing.transactions.count && loaded.canLoadMore
        return loaded
    }

    /// Jede echte Kategorie zählt mit all ihren Unterkategorien; `nil`
    /// („Ohne Kategorie“) nur, wenn es selbst Teil der Auswahl ist.
    static func resolvedCategoryIDs(_ requested: [UUID?], in categories: [Category]) -> Set<UUID?> {
        let hierarchy = CategoryHierarchy()
        var result: Set<UUID?> = []
        for entry in requested {
            if let id = entry {
                for descendant in hierarchy.descendantIDs(of: id, in: categories) {
                    result.insert(descendant)
                }
            } else {
                result.insert(nil)
            }
        }
        return result
    }

}
