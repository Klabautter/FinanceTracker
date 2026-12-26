import Foundation

/// Abgleich der gesamten Quelldatei vor der Dublettenerkennung. Immer nur
/// gebuchte Bewegungen einer einzigen Währung gegen ihren Saldo prüfen.
struct StatementReconciliation: Equatable, Sendable, Identifiable {
    let currency: CurrencyCode
    var debit: Decimal = 0
    var credit: Decimal = 0
    var opening: Decimal?
    var closing: Decimal?
    var runningBalanceConflict = false
    var feesIncluded: Decimal = 0
    var feesSeparate: Decimal = 0
    var id: String { currency.rawValue }
    var net: Decimal { credit - debit }
    var difference: Decimal? {
        guard let opening, let closing else { return nil }
        return closing - opening - net
    }
    var needsReview: Bool { runningBalanceConflict || (difference ?? 0) != 0 }

    static func check(_ transactions: [ImportedTransaction], lines: [String],
                      defaultCurrency: CurrencyCode, closing: ReportedBalance?,
                      monthFirst: Bool? = nil) -> [Self] {
        let grouped = Dictionary(grouping: transactions.filter { $0.status == .booked }, by: \.amount.currency)
        let opening = StatementBalanceExtractor.openingBalance(in: lines, currency: defaultCurrency, monthFirst: monthFirst)
        let statedEnd = StatementBalanceExtractor.undatedClosingAmount(in: lines, currency: defaultCurrency)
        return grouped.map { currency, payments in
            var check = Self(currency: currency)
            for entry in payments {
                let value = entry.amount.amount
                if value < 0 { check.debit -= value } else { check.credit += value }
                if entry.isSeparateFee { check.feesSeparate += abs(value) }
                if let fee = entry.includedFee { check.feesIncluded += fee }
            }
            let entries = balanceMovements(payments)
            if opening?.currency == currency { check.opening = opening?.amount }
            if closing?.amount.currency == currency { check.closing = closing?.amount.amount }
            if let statedEnd, statedEnd.currency == currency {
                if let inferred = check.closing, inferred != statedEnd.amount { check.runningBalanceConflict = true }
                check.closing = statedEnd.amount
            }
            guard entries.count > 1, entries.allSatisfy({ $0.balanceAfter != nil }) else { return check }
            // Auch absteigende Kontoauszüge und gleiche Buchungstage zulassen.
            var forward = true
            var backward = true
            for (a, b) in zip(entries, entries.dropFirst()) {
                guard let first = a.balanceAfter, let second = b.balanceAfter else { continue }
                if first + b.amount.amount != second { forward = false }
                if second + a.amount.amount != first { backward = false }
            }
            if !forward && !backward { check.runningBalanceConflict = true }
            if forward != backward, let first = forward ? entries.first : entries.last,
               let last = forward ? entries.last : entries.first, let firstBalance = first.balanceAfter {
                check.opening = check.opening ?? firstBalance - first.amount.amount
                check.closing = check.closing ?? last.balanceAfter
                if let value = check.closing, value != last.balanceAfter { check.runningBalanceConflict = true }
            }
            return check
        }.sorted { $0.id < $1.id }
    }

    /// Die Bank druckt nur einen Saldo je Zahlung, auch wenn sie eine
    /// zusätzliche Gebühr in derselben Zeile berechnet.
    static func balanceMovements(_ rows: [ImportedTransaction]) -> [ImportedTransaction] {
        guard rows.contains(where: \.isSeparateFee) else { return rows }
        var result: [ImportedTransaction] = []
        result.reserveCapacity(rows.count)
        for row in rows {
            if row.isSeparateFee, let payment = result.last, payment.amount.currency == row.amount.currency {
                result[result.count - 1].amount = payment.amount + row.amount
            } else {
                result.append(row)
            }
        }
        return result
    }

    /// Eine Gebühr entfällt als eigene Buchung nur, wenn der Saldo sie
    /// nachweislich schon enthält. Vorwärts und rückwärts gedruckte Auszüge
    /// dürfen dabei zu keiner unterschiedlichen Entscheidung führen.
    static func resolveFees(in rows: inout [ImportedTransaction]) {
        guard rows.contains(where: \.isSeparateFee) else { return }
        let booked = rows.indices.filter { rows[$0].status == .booked && !rows[$0].isSeparateFee }
        let currencies = Dictionary(grouping: booked) { rows[$0].amount.currency }
        var included = IndexSet()
        for indices in currencies.values where indices.count > 1 {
            func confirmed(in order: [Int]) -> IndexSet? {
                var fees = IndexSet()
                for (i, j) in zip(order, order.dropFirst()) {
                    guard let prior = rows[i].balanceAfter, let after = rows[j].balanceAfter else { return nil }
                    let delta = after - prior - rows[j].amount.amount
                    if j + 1 < rows.count, rows[j + 1].isSeparateFee {
                        if delta == 0 { fees.insert(j + 1) }
                        else if delta != rows[j + 1].amount.amount { return nil }
                    } else if delta != 0 { return nil }
                }
                return fees
            }
            let forward = confirmed(in: indices)
            let backward = confirmed(in: indices.reversed())
            if let forward, let backward { included.formUnion(forward.intersection(backward)) }
            else if let known = forward ?? backward { included.formUnion(known) }
        }
        guard !included.isEmpty else { return }
        for index in included { rows[index - 1].includedFee = abs(rows[index].amount.amount) }
        rows = rows.enumerated().compactMap { included.contains($0.offset) ? nil : $0.element }
    }
}
