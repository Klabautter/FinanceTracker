import Foundation

/// Baut den Export aus allen lokalen Daten (Roadmap #150).
/// WP30: Die Aufbereitung (CSV/String-Bau) läuft OFF-MAIN, der MainActor
/// sieht nur den Start der Repository-Loads und das Ergebnis-Dokument.
///
/// P2 Streaming: Transaktionen werden über `transactionPage` in Batches
/// geladen (DB-seitiges Paging via fetchOffset/fetchLimit) statt einer
/// Voll-Hydration, gleiche Spalten/Reihenfolge, gleiche Domain-API.
///
/// Exportiert die Buchungen so, wie die App sie zeigt: mit Notiz, Tags,
/// Prüfstatus, Ausschluss und Art aus den Annotationen des Nutzers.
///
/// Versioniert (Regel 34): Jede Zeile trägt `TransactionsCSVExporter
/// .formatVersion` in der Spalte `FormatVersion`. Der Export enthält nur
/// Buchungsdaten, nie Zugangsdaten oder Tokens eines Anbieters.
///
/// Aufrufer, die parallel zu einem Bankabruf exportieren könnten, rufen
/// `makeDocument` innerhalb von `BankSyncCoordinator.runExclusively` auf,
/// damit das Paging keinen halb geschriebenen Abruf liest.
enum CSVExportService {
    typealias Dependencies = any HasAccountRepository & HasCategoryRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    /// Batch-Größe für den Streaming-Export (DB-Paging).
    static let exportPageSize = 1000

    static func makeDocument(dependencies: Dependencies) async throws -> String {
        async let accountsTask = dependencies.accountRepository.accounts()
        async let categoriesTask = dependencies.categoryRepository.categories()
        async let tagsTask = dependencies.tagRepository.tags()

        let accounts = try await accountsTask
        let categories = try await categoriesTask
        let tags = try await tagsTask
        let input = TransactionsCSVExporter.Input(
            accounts: accounts,
            categories: categories,
            tags: tags
        )

        return try await buildCSVStreaming(dependencies: dependencies, input: input)
    }

    /// Batched CSV-Aufbau: Pages sind global nach displayDate sortiert
    /// (Store-Sortierung = Export-Sortierung), daher kein Re-Sort. Läuft
    /// nicht auf dem MainActor (Repository-Calls sind ModelActor-gebunden,
    /// String-Bau detached).
    private static func buildCSVStreaming(
        dependencies: Dependencies,
        input: TransactionsCSVExporter.Input
    ) async throws -> String {
        let exporter = TransactionsCSVExporter(input: input)
        let repository = dependencies.transactionRepository
        let pageSize = Self.exportPageSize
        // Paging-Loop (await suspends; kein MainActor-Block).
        var lines = [TransactionsCSVExporter.header.joined(separator: ",")]
        lines.reserveCapacity(1024)
        let isoFormatter = TransactionsCSVExporter.dayFormatter()
        var offset = 0
        while true {
            let page = try await repository.transactionPage(
                matching: TransactionQuery(),
                sort: .dateAscending,
                offset: offset,
                limit: pageSize
            )
            let transactions = try await dependencies.transactionAnnotationRepository
                .applyingAnnotations(to: page.transactions)
            for txn in transactions {
                lines.append(exporter.csvRow(for: txn, isoFormatter: isoFormatter))
            }
            if !page.hasMore || page.transactions.isEmpty { break }
            offset += page.transactions.count
        }
        let finishedLines = lines
        return await Task.detached(priority: .userInitiated) {
            PerfSignpost.measure("CSVExport") {
                finishedLines.joined(separator: "\r\n") + "\r\n"
            }
        }.value
    }

    static func defaultFileName(now: Date = Date()) -> String {
        "FinanceTracker-Export-\(TransactionsCSVExporter.dayFormatter().string(from: now)).csv"
    }
}
