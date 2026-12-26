import Foundation

/// Führt Enable-Banking-Buchungen mit derselben ID („eb-<entry_reference>",
/// gleiches Konto, gleiche Währung) zusammen. Solche Doppelten entstehen,
/// wenn zwei Geräte dieselbe Buchung abrufen und sich danach abgleichen: Der
/// Abgleich ordnet Buchungen nach ihrer UUID zu.
///
/// Die älteste Zeile bleibt (Kategorie, Notiz, Tags des Nutzers), die
/// Provider-Fakten kommen von der neuesten. Idempotent.
struct EnableBankingExternalIDMigration: Sendable {
    let transactionRepository: any TransactionRepository

    struct Outcome: Sendable, Equatable {
        var merged = 0
    }

    @discardableResult
    func run() async throws -> Outcome {
        // Läuft bei jedem Start: Über die leichte Projection nur die Gruppen
        // mit mehreren Zeilen finden und nur deren Buchungen vollständig
        // laden. Bei 100.000 Buchungen hielte ein Voll-Load sonst rund 500 MB.
        var idsByKey: [String: [UUID]] = [:]
        for try await slice in transactionRepository.lightTransactionSlices() {
            for (key, rows) in Self.groups(of: slice) {
                idsByKey[key, default: []] += rows.map(\.id)
            }
        }
        let candidateIDs = idsByKey.values.filter { $0.count > 1 }.flatMap { $0 }
        guard !candidateIDs.isEmpty else { return Outcome() }
        var transactions: [Transaction] = []
        for start in stride(from: 0, to: candidateIDs.count, by: 1_000) {
            transactions += try await transactionRepository.transactions(
                ids: Set(candidateIDs[start..<min(start + 1_000, candidateIDs.count)])
            )
        }
        return try await merge(transactions)
    }

    /// Dasselbe für ein Konto in einem Zeitraum, über eine gezielte Abfrage
    /// statt über den ganzen Bestand. Der Bankabruf ruft das vor seinem Abgleich für den Zeitraum der Antwort auf.
    @discardableResult
    func run(accountID: UUID, within interval: DateInterval) async throws -> Outcome {
        var query = TransactionQuery()
        query.accountIDs = [accountID]
        query.sources = [.openBanking]
        query.dateInterval = interval
        let transactions = try await transactionRepository.transactions(matching: query)
        return try await merge(transactions)
    }

    private func merge(_ transactions: [Transaction]) async throws -> Outcome {
        var updates: [Transaction] = []
        var deletions = Set<UUID>()
        var outcome = Outcome()
        for rows in Self.groups(of: transactions).values where rows.count > 1 {
            let ordered = rows.sorted { $0.createdAt < $1.createdAt }
            guard var kept = ordered.first, let newest = ordered.last else { continue }
            // Nur echte Doppelte zusammenführen: gleicher Betrag, gleicher Tag.
            let duplicates = ordered.dropFirst().filter { Self.isSameBooking($0, kept) }
            if !duplicates.isEmpty, Self.isSameBooking(newest, kept) {
                kept.rawMerchantName = newest.rawMerchantName
                kept.merchantID = newest.merchantID
                kept.merchantDisplayName = newest.merchantDisplayName
                kept.rawDescription = newest.rawDescription ?? kept.rawDescription
                kept.sourceFingerprint = newest.sourceFingerprint
                if kept.categoryID == nil {
                    kept.categoryID = newest.categoryID
                    kept.kind = newest.kind
                }
                kept.updatedAt = Date()
                updates.append(kept)
            }
            for duplicate in duplicates {
                deletions.insert(duplicate.id)
                outcome.merged += 1
            }
        }

        if !deletions.isEmpty {
            try await transactionRepository.deleteTransactions(ids: deletions)
        }
        if !updates.isEmpty {
            try await transactionRepository.upsert(updates)
        }
        return outcome
    }

    /// Gruppen je Konto + Währung + ID (nur Enable-Banking-Zeilen).
    private static func groups(of transactions: [Transaction]) -> [String: [Transaction]] {
        var groups: [String: [Transaction]] = [:]
        for transaction in transactions where transaction.source == .openBanking {
            guard let externalID = transaction.externalID, externalID.hasPrefix("eb-") else { continue }
            let key = "\(transaction.accountID.uuidString)|\(transaction.amount.currency.rawValue)|\(externalID)"
            groups[key, default: []].append(transaction)
        }
        return groups
    }

    private static func isSameBooking(_ lhs: Transaction, _ rhs: Transaction) -> Bool {
        lhs.amount == rhs.amount
            && lhs.status == rhs.status
            && Calendar(identifier: .gregorian).isDate(lhs.displayDate, inSameDayAs: rhs.displayDate)
    }
}
