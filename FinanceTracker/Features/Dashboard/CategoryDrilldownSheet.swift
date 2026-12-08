import SwiftUI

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
    }

    private var transactionList: some View {
        Form {
            ForEach(model.transactions) { txn in
                TransactionRowView(transaction: txn, category: nil, detail: .description, markColor: model.category?.colorToken.pastel)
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
            let visibleIDs = calculator?.transactionIDsContributing(
                to: selectedCategoryIDs, transactions: effective, splitLines: splits
            ) ?? []
            transactions.append(contentsOf: effective.filter { visibleIDs.contains($0.id) })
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
