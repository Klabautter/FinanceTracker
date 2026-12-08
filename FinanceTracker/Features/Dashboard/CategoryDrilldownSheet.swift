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
    typealias Dependencies = any HasCategoryRepository & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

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
        scope: AnalyticsScope? = nil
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
            scope: scope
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
                        message: String(localized: "Für „\(categoryName)“ wurden im ausgewählten Zeitraum keine Ausgaben gefunden."),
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
                }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
        .task { await model.load() }
        .sheet(item: $selectedTransaction, onDismiss: { Task { await model.load() } }) { transaction in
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

    private var transactionList: some View {
        Form {
            Section {
                LabeledContent("Geladene Transaktionen", value: "\(model.transactions.count)")
                ForEach(model.totals, id: \.currency) { total in
                    LabeledContent("Summe") {
                        Text(PrivacyAwareMoney.string(total, privacy: privacyState))
                            .monospacedDigit()
                    }
                }
            }
            ForEach(model.transactions) { txn in
                Button {
                    selectedTransaction = txn
                } label: {
                    VStack(alignment: .leading, spacing: AppSpacing.xs) {
                        TransactionRowView(transaction: model.displayTransaction(for: txn), category: nil, detail: .description, markColor: model.category?.colorToken.pastel)
                        if let original = model.rowAmounts(for: txn)?.originalAmount {
                            Text(PrivacyAwareMoney.signed(original, privacy: privacyState))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityLabel(PrivacyAwareMoney.accessibilityLabel(original, privacy: privacyState, signed: true))
                        }
                        if model.hasSplitPortion(txn.id) {
                            Text("Kategorieanteil der aufgeteilten Transaktion")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
            }
            if model.canLoadMore {
                Button {
                    Task { await model.loadNextPage() }
                } label: {
                    if model.isLoadingPage {
                        ProgressView()
                    } else {
                        Text("Weitere laden")
                    }
                }
                .disabled(model.isLoadingPage)
            }
            if let actionError = model.actionError {
                InlineNotice(message: actionError, tone: .warning)
            }
        }
        .financeFormStyle()
    }

}

@MainActor
@Observable
final class CategoryDrilldownModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository & HasTransactionSplitRepository

    /// Gewählte Kategorien wie übergeben (`nil` = „Ohne Kategorie“).
    let requestedCategoryIDs: [UUID?]
    private let dateInterval: DateInterval
    private let currency: CurrencyCode
    private let dependencies: Dependencies
    private let effectiveTransactionResolver = EffectiveTransactionResolver()
    private var calculator: AnalyticsCalculator?
    private let pageSize: Int
    private let scope: AnalyticsScope?
    /// Aufgelöste Auswahl inklusive aller Unterkategorien.
    private(set) var selectedCategoryIDs: Set<UUID?> = []
    /// Die gezeigte Kategorie, für die Farbe der Zeilen.
    private(set) var category: Category?
    private var rawOffset = 0

    private(set) var transactions: [Transaction] = []
    private var splitPortions: [UUID: Money] = [:]
    private var displayAmounts: [UUID: DrilldownRowAmounts] = [:]

    func rowAmounts(for transaction: Transaction) -> DrilldownRowAmounts? {
        displayAmounts[transaction.id]
    }

    func hasSplitPortion(_ id: UUID) -> Bool { splitPortions[id] != nil }

    func displayTransaction(for transaction: Transaction) -> Transaction {
        guard let portion = displayAmounts[transaction.id] else { return transaction }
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
    private(set) var canLoadMore = false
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
        scope: AnalyticsScope? = nil
    ) {
        self.requestedCategoryIDs = categoryIDs
        self.dateInterval = dateInterval
        self.currency = currency
        self.dependencies = dependencies
        self.pageSize = pageSize
        self.scope = scope
    }

    func load() async {
        loadState = .loading
        actionError = nil
        transactions = []
        splitPortions = [:]
        displayAmounts = [:]
        rawOffset = 0
        var failure: String?
        defer { loadState = failure.map { .failed($0) } ?? .loaded }

        do {
            let categories = try await dependencies.categoryRepository.categories()
            // Farbe nur bei genau einer echten Kategorie; ein Sammelposten
            // bleibt neutral.
            if requestedCategoryIDs.count == 1, let only = requestedCategoryIDs.first, let id = only {
                category = categories.first { $0.id == id }
            } else {
                category = nil
            }
            selectedCategoryIDs = Self.resolvedCategoryIDs(requestedCategoryIDs, in: categories)
            calculator = AnalyticsCalculator(baseCurrency: currency, converter: await dependencies.fxRateProvider.converter())
            try await appendPagesUntilVisible()
        } catch {
            failure = String(localized: "Transaktionen konnten nicht geladen werden.")
            transactions = []
            canLoadMore = false
        }
    }

    func loadNextPage() async {
        guard canLoadMore, !isLoadingPage else { return }
        isLoadingPage = true
        defer { isLoadingPage = false }
        do {
            try await appendPagesUntilVisible()
        } catch {
            actionError = String(localized: "Weitere Transaktionen konnten nicht geladen werden.")
        }
    }

    private func appendPagesUntilVisible() async throws {
        let visibleCountBeforeLoad = transactions.count
        repeat {
            var query = scope?.query ?? TransactionQuery()
            // Kategorie wird nach effektiven Fakten und Splits ausgewertet.
            query.categoryIDs = []
            query.dateInterval = dateInterval

            let page = try await dependencies.transactionRepository.transactionPage(
                matching: query,
                sort: .dateDescending,
                offset: rawOffset,
                limit: pageSize
            )
            rawOffset += page.transactions.count
            canLoadMore = page.hasMore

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
            let rows = calculator?.spendingRowsContributing(
                to: selectedCategoryIDs, transactions: effective, splitLines: splits
            ) ?? []
            // Dieselbe Kategorie-/Split-/Netto-Semantik ohne FX ergibt die
            // Originalanteile. Je Währung getrennt, nie durch Rückrechnung.
            var originals: [UUID: Money] = [:]
            for (originalCurrency, group) in Dictionary(grouping: effective, by: { $0.amount.currency })
                where originalCurrency != currency {
                let originalRows = AnalyticsCalculator(baseCurrency: originalCurrency)
                    .spendingRowsContributing(to: selectedCategoryIDs, transactions: group, splitLines: splits)
                for row in originalRows {
                    originals[row.id] = Money(amount: -row.amount.amount, currency: originalCurrency)
                }
            }
            let visibleIDs = Set(rows.map(\.id))
            let visible = effective.filter { visibleIDs.contains($0.id) }
            let splitIDs = Set(splits.map(\.parentTransactionID))
            for row in rows {
                // Zeilen behalten das Vorzeichen der Transaktionsliste (Kauf
                // negativ, Erstattung positiv); der Betrag der Summe entspricht
                // dem Netto-Wert der Kategoriekarte.
                let displayed = Money(amount: -row.amount.amount, currency: row.amount.currency)
                displayAmounts[row.id] = DrilldownRowAmounts(baseAmount: displayed, originalAmount: originals[row.id])
                if splitIDs.contains(row.id) { splitPortions[row.id] = displayed }
            }
            transactions.append(contentsOf: visible)
        } while transactions.count == visibleCountBeforeLoad && canLoadMore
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
