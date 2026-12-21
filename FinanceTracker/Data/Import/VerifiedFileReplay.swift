import Foundation

/// Ein neuer PDF-Reader kann Zeilenumbrüche anders zusammensetzen. Dadurch
/// ändert sich der Text-Fingerprint, obwohl dieselbe Datei schon vollständig
/// auf diesem Konto liegt. Der Dateihash allein reicht als Nachweis nie aus.
struct VerifiedFileReplay {
    let duplicates: IndexSet
    let dateCorrections: [Int: Transaction]

    private struct Key: Hashable {
        let date: Date
        let amount: Money
        let status: TransactionStatus
        let transactionID: String?
    }

    static func verify(
        matchingBatches: [ImportBatch], existing: [Transaction], accountID: UUID,
        source: TransactionSource, parsed: ProviderParseResult
    ) -> Self? {
        let count = parsed.transactions.count
        guard !matchingBatches.isEmpty, count > 0, parsed.issues.isEmpty,
              source == .genericCSV else { return nil }
        let candidates = matchingBatches.filter {
            $0.importedCount == count && $0.failedCount == 0 && $0.updatedCount == 0
                && $0.duplicateCount == 0
        }
        let ids = Set(candidates.map(\.id))
        guard !ids.isEmpty else { return nil }
        let sources = source.filterQuerySources
        let grouped = Dictionary(grouping: existing.filter {
            $0.accountID == accountID && sources.contains($0.source) && $0.importBatchID.map(ids.contains) == true
        }, by: \.importBatchID)
        for batch in candidates {
            guard let prior = grouped[batch.id], prior.count <= count,
                  prior.allSatisfy({ $0.source.rawValue == batch.sourceRaw }) else { continue }
            if let replay = match(prior, parsed: parsed, source: source) { return replay }
        }
        return nil
    }

    private static func match(_ prior: [Transaction], parsed: ProviderParseResult, source: TransactionSource) -> Self? {
        var available: [Key: [Transaction]] = [:]
        for row in prior {
            guard let date = row.bookedAt ?? row.authorizedAt else { return nil }
            let key = Key(date: date, amount: row.amount, status: row.status,
                          transactionID: parsed.hasStableTransactionIDs ? row.externalID : nil)
            available[key, default: []].append(row)
        }
        var incoming: [Key: [Int]] = [:]
        for (index, row) in parsed.transactions.enumerated() {
            guard let date = row.bookedAt ?? row.authorizedAt else { return nil }
            let key = Key(date: date, amount: row.amount, status: row.status,
                          transactionID: parsed.hasStableTransactionIDs ? row.externalID : nil)
            incoming[key, default: []].append(index)
        }
        var duplicates = IndexSet()
        for (key, indices) in incoming where available[key]?.count == indices.count {
            available.removeValue(forKey: key)
            for index in indices { duplicates.insert(index) }
        }
        if prior.count < parsed.transactions.count {
            // Nachträglich gelöschte Zeilen dürfen wieder eingelesen werden.
            // Bei ungleicher Anzahl gleichartiger Zahlungen entscheidet für
            // die gesamte Gruppe der normale Vergleich per Fingerprint/ID.
            guard available.allSatisfy({ (incoming[$0.key]?.count ?? 0) > $0.value.count }) else { return nil }
            return Self(duplicates: duplicates, dateCorrections: [:])
        }

        // Ältere Auszüge wurden teils unter der Valuta gebucht. Nur wenn
        // ein einziger passender Beleg mit unverändertem Text übrig ist,
        // beide Daten als rückgängig machbare Aktualisierung vorschlagen.
        var corrections: [Int: Transaction] = [:]
        for index in parsed.transactions.indices where !duplicates.contains(index) {
            let row = parsed.transactions[index]
            guard row.status == .booked, let day = row.bookedAt, let value = row.valueDate,
                  day != value else { return nil }
            let key = Key(date: value, amount: row.amount, status: row.status,
                          transactionID: parsed.hasStableTransactionIDs ? row.externalID : nil)
            guard available[key]?.count == 1, let old = available[key]?.popLast(),
                  old.source == source, old.bookedAt == value, old.valueDate == nil,
                  old.rawDescription == row.rawDescription, old.rawMerchantName == row.rawMerchantName,
                  row.rawDescription != nil || row.rawMerchantName != nil else { return nil }
            corrections[index] = old
        }
        return Self(duplicates: duplicates, dateCorrections: corrections)
    }
}
