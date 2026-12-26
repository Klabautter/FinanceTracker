import Foundation

struct LoadTransactionCollection: Sendable {
    let transactionRepository: any TransactionRepository
    let annotationRepository: any TransactionAnnotationRepository

    private let membershipResolver = TransactionCollectionResolver()
    private let effectiveResolver = EffectiveTransactionResolver()
    private let summaryCalculator = TransactionCollectionSummaryCalculator()

    /// Lädt mehrere Töpfe über einen gemeinsamen Transaktions- und
    /// Annotationspfad. Der Zeit-/Konten-Superset wird genau einmal aus der
    /// Persistenz geholt; manuell eingeschlossene Buchungen werden ebenfalls
    /// in einem einzigen ID-Batch ergänzt.
    func snapshots(
        collections: [TransactionCollection],
        overrides: [TransactionCollectionOverride]
    ) async throws -> [TransactionCollectionSnapshot] {
        guard !collections.isEmpty else { return [] }

        let start = collections.map(\.startDate).min() ?? .distantPast
        let end = collections.map(\.endDateExclusive).max() ?? .distantFuture
        let accountIDs = collections.reduce(into: Set<UUID>()) { result, collection in
            result.formUnion(collection.accountIDs)
        }
        let includeIDs = Set(overrides.lazy.filter { $0.decision == .include }.map(\.transactionID))
        let query = TransactionQuery(
            dateInterval: DateInterval(start: start, end: end),
            accountIDs: accountIDs
        )

        async let automaticTask = transactionRepository.transactions(matching: query)
        async let includedTask = transactionRepository.transactions(ids: includeIDs)
        let candidates = try await automaticTask + includedTask
        let unique = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let transactionIDs = Set(unique.keys)
        let annotations = try await annotationRepository.annotations(transactionIDs: transactionIDs)
        let effective = effectiveResolver.applying(annotations: annotations, to: Array(unique.values))
        let transactionsByID = Dictionary(uniqueKeysWithValues: effective.map { ($0.id, $0) })
        let transactionsByAccountID = Dictionary(grouping: effective, by: \.accountID)
        let overridesByCollectionID = Dictionary(grouping: overrides, by: \.collectionID)

        return collections.map { collection in
            let collectionOverrides = overridesByCollectionID[collection.id] ?? []
            let overridesByTransactionID = Dictionary(
                collectionOverrides.map { ($0.transactionID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var scoped = collection.accountIDs.flatMap { transactionsByAccountID[$0] ?? [] }
            scoped += collectionOverrides.compactMap { override in
                guard override.decision == .include else { return nil }
                return transactionsByID[override.transactionID]
            }
            let uniqueScoped = Dictionary(
                scoped.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let resolved = uniqueScoped.values.filter {
                membershipResolver.contains(
                    $0,
                    in: collection,
                    override: overridesByTransactionID[$0.id]
                )
            }
            let sorted = resolved.sorted {
                ($0.displayDate, $0.id.uuidString) > ($1.displayDate, $1.id.uuidString)
            }
            return TransactionCollectionSnapshot(
                collection: collection,
                transactions: sorted,
                currencySummaries: summaryCalculator.summaries(for: sorted)
            )
        }
    }
}
