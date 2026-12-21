import Foundation

/// Ein Export kann die Autorisierung und die endgültige Abrechnung derselben
/// Zahlung enthalten. Eine Zeile umfasst auch ihre separat ausgewiesene Gebühr.
struct StatementRowVersions {
    private struct Key: Hashable {
        let id: String
        let currency: CurrencyCode
    }

    private struct Row {
        let number: Int
        let range: Range<Int>
    }

    private var first: [Key: Row] = [:]
    private var repeated: [Key: [Row]] = [:]

    mutating func record(id: String, currency: CurrencyCode, number: Int, range: Range<Int>) {
        let key = Key(id: id, currency: currency)
        let row = Row(number: number, range: range)
        if let original = first[key] {
            repeated[key, default: [original]].append(row)
        } else {
            first[key] = row
        }
    }

    /// Die Reihenfolge der endgültigen Zeilen bleibt für den Saldoabgleich
    /// erhalten. Bei widersprüchlichen Kennungen lässt sich die ID-Spalte in
    /// der Vorschau abwählen. Bis dahin wird keine der Varianten gebucht.
    func resolve(in transactions: inout [ImportedTransaction], issues: inout [ImportRowIssue]) throws
        -> (pending: Int, duplicates: Int) {
        guard !repeated.isEmpty else { return (0, 0) }
        var excluded = IndexSet()
        var pendingCount = 0
        var duplicateCount = 0
        for rows in repeated.values {
            try Task.checkCancellation()
            var pending: Row?
            var final: Row?
            var conflict = false
            for row in rows {
                let isPending = transactions[row.range.lowerBound].status == .pending
                if let other = isPending ? pending : final {
                    if !transactions[other.range].elementsEqual(transactions[row.range]) {
                        conflict = true
                        break
                    }
                    excluded.insert(integersIn: row.range)
                } else if isPending {
                    pending = row
                } else {
                    final = row
                }
            }
            if !conflict, let pending, let final {
                let authorization = transactions[pending.range.lowerBound]
                let index = final.range.lowerBound
                if authorization.amount.isNegative == transactions[index].amount.isNegative {
                    for position in final.range where transactions[position].authorizedAt == nil {
                        transactions[position].authorizedAt = authorization.authorizedAt
                    }
                    excluded.insert(integersIn: pending.range)
                    pendingCount += 1
                } else {
                    conflict = true
                }
            }
            if conflict {
                for row in rows {
                    excluded.insert(integersIn: row.range)
                    issues.append(ImportRowIssue(rowIndex: row.number, reason: String(localized: "Widersprüchliche Angaben zur selben Transaktions-ID. Prüfe die ID-Spalte und die betroffenen Zeilen.")))
                }
            } else {
                duplicateCount += rows.count - (pending == nil ? 0 : 1) - (final == nil ? 0 : 1)
            }
        }
        issues.sort { $0.rowIndex < $1.rowIndex }
        transactions = transactions.enumerated().compactMap { excluded.contains($0.offset) ? nil : $0.element }
        return (pendingCount, duplicateCount)
    }
}
