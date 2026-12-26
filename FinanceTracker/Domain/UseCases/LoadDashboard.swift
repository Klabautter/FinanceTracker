import Foundation

struct LoadDashboardRequest: Sendable {
    let currentMonthInterval: DateInterval
    let previousMonthInterval: DateInterval?
    let historyInterval: DateInterval
}

struct LoadDashboardResult: Sendable {
    let current: AnalyticsSnapshot
    /// Derselbe annotierte Monat und Kursstand wie im Verlauf. Die Tagesliste
    /// zeigt jede Buchung genau einmal, auch wenn sie aufgeteilt wurde.
    let bookingsByDay: [Date: DashboardBookings]
    let previous: AnalyticsSnapshot?
    let recentTransactions: [Transaction]
    let historyTransactions: [Transaction]
    let categories: [Category]
    /// FX-Snapshot, mit dem die Aggregate umgerechnet wurden (`nil` = keine
    /// Fremdwährung im Scope, kein Fetch nötig). Quelle (live/cache/fallback)
    /// + Stand bleiben für UI-Debug sichtbar; ein Fallback blockiert nie.
    let fxSnapshot: FXRateSnapshot?
}

struct LoadDashboard: Sendable {
    private let transactionRepository: any TransactionRepository
    private let transactionAnnotationRepository: any TransactionAnnotationRepository
    private let transactionSplitRepository: any TransactionSplitRepository
    private let categoryRepository: any CategoryRepository
    private let effectiveTransactionResolver = EffectiveTransactionResolver()

    init(
        transactionRepository: any TransactionRepository,
        transactionAnnotationRepository: any TransactionAnnotationRepository,
        transactionSplitRepository: any TransactionSplitRepository,
        categoryRepository: any CategoryRepository
    ) {
        self.transactionRepository = transactionRepository
        self.transactionAnnotationRepository = transactionAnnotationRepository
        self.transactionSplitRepository = transactionSplitRepository
        self.categoryRepository = categoryRepository
    }

    /// Produkt-Pfad: Der Converter stammt aus dem FX-Snapshot (live →
    /// 24h-Cache → statischer Fallback, #19/#35). Gefetcht wird nur bei
    /// Fremdwährung im Scope: reine EUR-Scopes brauchen kein I/O und
    /// bleiben deterministisch (kein Netzwerk, kein Cache-Zugriff).
    func execute(
        _ request: LoadDashboardRequest,
        baseCurrency: CurrencyCode,
        fxRateProvider: any FXRateProvider,
        calendar: Calendar = .current
    ) async throws -> LoadDashboardResult {
        let data = try await loadData(request)
        let fxSnapshot = await fxRateProvider.snapshot(ifForeignIn: data.historyTransactions, baseCurrency: baseCurrency)
        let calculator = AnalyticsCalculator(
            baseCurrency: baseCurrency,
            converter: fxSnapshot?.converter ?? CurrencyConverter()
        )
        return compute(
            request: request,
            data: data,
            calculator: calculator,
            calendar: calendar,
            fxSnapshot: fxSnapshot
        )
    }

    /// Geladene + effektive (annotierte) Rohdaten: noch ohne Aggregation.
    private struct LoadedData: Sendable {
        let historyTransactions: [Transaction]
        let recentTransactions: [Transaction]
        let categories: [Category]
        let splitLines: [TransactionSplitLine]
    }

    private func loadData(_ request: LoadDashboardRequest) async throws -> LoadedData {
        try Task.checkCancellation()
        let intervalStart = min(
            min(
                request.historyInterval.start,
                request.previousMonthInterval?.start ?? request.currentMonthInterval.start
            ),
            request.currentMonthInterval.start
        )
        let intervalEnd = max(
            max(
                request.historyInterval.end,
                request.previousMonthInterval?.end ?? request.currentMonthInterval.end
            ),
            request.currentMonthInterval.end
        )
        async let historyTransactions = transactionRepository.transactions(
            matching: TransactionQuery(dateInterval: DateInterval(start: intervalStart, end: intervalEnd))
        )
        async let recentTransactions = transactionRepository.recentTransactions(limit: 8)
        async let categories = categoryRepository.categories()

        let resolvedCategories = try await categories
        let rawHistoryTransactions = try await historyTransactions
        let rawRecentTransactions = try await recentTransactions
        try Task.checkCancellation()
        // Für die beiden Abfragen genügen die IDs. Die oft umfangreiche
        // Historie bleibt in ihrer ursprünglichen Reihenfolge im Array.
        let historyIDs = Set(rawHistoryTransactions.lazy.map(\.id))
        let annotations = try await transactionAnnotationRepository.annotations(
            transactionIDs: historyIDs.union(rawRecentTransactions.lazy.map(\.id))
        )
        let splitLines = try await transactionSplitRepository.splitLines(parentTransactionIDs: historyIDs)
        try Task.checkCancellation()
        let byID = Dictionary(
            annotations.map { ($0.transactionID, $0) }, uniquingKeysWith: { first, _ in first }
        )
        return LoadedData(
            historyTransactions: effectiveTransactionResolver.applying(annotationsByID: byID, to: rawHistoryTransactions),
            recentTransactions: effectiveTransactionResolver.applying(annotationsByID: byID, to: rawRecentTransactions),
            categories: resolvedCategories,
            splitLines: splitLines
        )
    }

    private func compute(
        request: LoadDashboardRequest,
        data: LoadedData,
        calculator: AnalyticsCalculator,
        calendar: Calendar,
        fxSnapshot: FXRateSnapshot?
    ) -> LoadDashboardResult {
        let resolvedCurrentTransactions = data.historyTransactions.filter {
            request.currentMonthInterval.containsHalfOpen($0.displayDate)
        }
        let scopedHistoryTransactions = data.historyTransactions.filter {
            request.historyInterval.containsHalfOpen($0.displayDate)
        }

        let currentSnapshot = calculator.snapshot(
            transactions: resolvedCurrentTransactions,
            categories: data.categories,
            calendar: calendar,
            splitLines: data.splitLines
        )

        var previousSnapshot: AnalyticsSnapshot?
        if let previousInterval = request.previousMonthInterval {
            previousSnapshot = calculator.snapshot(
                transactions: data.historyTransactions.filter {
                previousInterval.containsHalfOpen($0.displayDate)
                },
                categories: data.categories,
                calendar: calendar,
                splitLines: data.splitLines
            )
        }

        return LoadDashboardResult(
            current: currentSnapshot,
            bookingsByDay: calculator.bookingsByDay(resolvedCurrentTransactions, calendar: calendar),
            previous: previousSnapshot,
            recentTransactions: data.recentTransactions,
            historyTransactions: scopedHistoryTransactions,
            categories: data.categories,
            fxSnapshot: fxSnapshot
        )
    }
}
