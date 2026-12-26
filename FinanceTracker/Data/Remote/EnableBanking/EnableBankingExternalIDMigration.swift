import Foundation

/// Führt Enable-Banking-Buchungen mit derselben ID („eb-<entry_reference>",
/// gleiches Konto, gleiche Währung) zusammen. Solche Doppelten entstehen,
/// wenn zwei Geräte dieselbe Buchung abrufen und sich danach abgleichen: Der
/// Abgleich ordnet Buchungen nach ihrer UUID zu.
///
/// Die älteste Zeile bleibt, die Provider-Fakten kommen von der neuesten.
/// Was der Nutzer an den übrigen angelegt hat, zieht mit um. Idempotent.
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
        var keptRows: [Transaction] = []
        var removing: [Transaction.ID: Transaction.ID] = [:]
        for rows in Self.groups(of: transactions).values where rows.count > 1 {
            let ordered = rows.sorted(by: Self.isOlder)
            guard var kept = ordered.first else { continue }
            // Nur echte Doppelte zusammenführen: gleicher Betrag, gleicher Tag.
            let duplicates = ordered.dropFirst().filter { Self.isSameBooking($0, kept) }
            guard let newest = duplicates.last else { continue }
            kept.rawMerchantName = newest.rawMerchantName
            kept.merchantID = newest.merchantID
            kept.merchantDisplayName = newest.merchantDisplayName
            kept.rawDescription = newest.rawDescription ?? kept.rawDescription
            kept.sourceFingerprint = newest.sourceFingerprint
            // Weichen die Kategorien ab, gilt die zuletzt geänderte. Eine Zeile,
            // die seit dem Abruf niemand angefasst hat, trägt nur die
            // automatische Einordnung und ersetzt keine vorhandene.
            let categorized = ([kept] + duplicates).filter { $0.categoryID != nil }
            let edited = categorized.filter { $0.updatedAt.timeIntervalSince($0.createdAt) >= 1 }
            if let source = edited.max(by: { $0.updatedAt < $1.updatedAt }) ?? categorized.first {
                kept.categoryID = source.categoryID
                kept.kind = source.kind
            }
            kept.updatedAt = Date()
            keptRows.append(kept)
            for duplicate in duplicates {
                removing[duplicate.id] = kept.id
            }
        }
        guard !removing.isEmpty else { return Outcome() }
        try await transactionRepository.mergeTransactions(into: keptRows, removing: removing)
        return Outcome(merged: removing.count)
    }

    /// Auf beiden Geräten dieselbe Reihenfolge, sonst löschte jedes die Zeile,
    /// die das andere behält. Der Abgleich überträgt nur ganze Sekunden.
    private static func isOlder(_ lhs: Transaction, _ rhs: Transaction) -> Bool {
        let left = lhs.createdAt.timeIntervalSince1970.rounded(.down)
        let right = rhs.createdAt.timeIntervalSince1970.rounded(.down)
        return left == right ? lhs.id.uuidString < rhs.id.uuidString : left < right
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
