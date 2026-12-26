import Foundation

/// Auffälligkeiten, die die App von sich aus nennt, statt nur Zahlen zu
/// zeigen: ein Abo wurde teurer, eine Abbuchung kam doppelt, ein Betrag ist
/// für den Händler ungewöhnlich hoch. Alles lokal aus den vorhandenen
/// Buchungen. Hochrechnungen stehen beim Budget selbst (`BudgetPace`).
struct SpendingInsight: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable, Hashable {
        case subscriptionPriceIncrease
        case possibleDuplicate
        case unusuallyHigh
    }

    let kind: Kind
    /// Stabil je Ursache, damit „Ausblenden" bei der nächsten Berechnung hält.
    let id: String
    let title: String
    let detail: String
    /// Buchungen, um die es geht (zum Öffnen in der Liste).
    let transactionIDs: [UUID]
    /// Größer = wichtiger (Sortierung).
    let weight: Int
}

struct SpendingInsightDetector: Sendable {
    /// Nur Ereignisse der letzten Tage zählen als neu.
    var recentDays = 35
    var duplicateWindowDays = 2
    var unusualFactor: Decimal = 3
    var unusualMinimum: Decimal = 50
    var priceIncreaseMinimumFraction: Decimal = Decimal(string: "0.03")!

    func detect(
        transactions: [Transaction],
        commitments: [RecurringCommitment],
        now: Date,
        calendar: Calendar = .current,
        limit: Int = 5
    ) -> [SpendingInsight] {
        let policy = CashflowPolicy.shared
        let expenses = transactions.filter { txn in
            guard txn.status.isEffective, !policy.isExcluded(txn), txn.kind != .transfer else { return false }
            if case .spending(let delta) = policy.contribution(for: txn) { return delta > 0 }
            return false
        }
        guard let recentStart = calendar.date(byAdding: .day, value: -recentDays, to: now) else { return [] }

        var insights: [SpendingInsight] = []
        insights += priceIncreases(commitments: commitments, transactions: transactions, recentStart: recentStart, calendar: calendar)
        insights += duplicates(expenses: expenses, recentStart: recentStart, calendar: calendar)
        insights += unusual(expenses: expenses, recentStart: recentStart)
        return Array(insights.sorted { $0.weight != $1.weight ? $0.weight > $1.weight : $0.id < $1.id }.prefix(limit))
    }

    // MARK: - Abo teurer

    private func priceIncreases(
        commitments: [RecurringCommitment],
        transactions: [Transaction],
        recentStart: Date,
        calendar: Calendar
    ) -> [SpendingInsight] {
        commitments.compactMap { commitment -> SpendingInsight? in
            guard commitment.status == .active, commitment.direction == .expense,
                  commitment.matchingMerchantKey != nil else { return nil }
            let charges = RecurringPaymentMatcher.merchantTransactions(for: commitment, in: transactions)
                .sorted { $0.displayDate < $1.displayDate }
            guard let (previous, latest) = lastTwoCharges(of: commitment, in: charges, calendar: calendar),
                  latest.displayDate >= recentStart else { return nil }

            // Bei Fremdwährungsabbuchungen in gleicher Originalwährung die
            // Originalbeträge vergleichen, damit reine Wechselkursschwankungen
            // nicht als Preiserhöhung erscheinen.
            let new: Decimal
            let old: Decimal
            let currency: CurrencyCode
            if let latestOrig = latest.originalAmount,
               let previousOrig = previous.originalAmount,
               let origCurrency = latest.originalCurrency,
               origCurrency == previous.originalCurrency {
                new = abs(latestOrig)
                old = abs(previousOrig)
                currency = origCurrency
            } else {
                new = abs(latest.amount.amount)
                old = abs(previous.amount.amount)
                currency = latest.amount.currency
            }
            guard old > 0, new - old > max(Decimal(string: "0.50")!, old * priceIncreaseMinimumFraction) else { return nil }
            return SpendingInsight(
                kind: .subscriptionPriceIncrease,
                id: "price-\(commitment.id.uuidString)-\(latest.id.uuidString)",
                title: String(localized: "\(commitment.name) ist teurer geworden"),
                detail: String(localized: "Zuletzt \(Self.format(new, currency)) statt \(Self.format(old, currency)). Lohnt sich ein Blick in den Vertrag?"),
                transactionIDs: [previous.id, latest.id],
                weight: 3
            )
        }
    }

    /// Die letzte Abbuchung eines Abos und die des Turnus davor. Parallele
    /// Abbuchungen beim selben Händler (z. B. zwei getrennte OpenAI-Abos am 8.
    /// in EUR und am 28. in USD) haben eine andere Originalwährung oder liegen
    /// zu dicht beieinander und werden nicht gegeneinander verglichen.
    private func lastTwoCharges(
        of commitment: RecurringCommitment,
        in charges: [Transaction],
        calendar: Calendar
    ) -> (previous: Transaction, latest: Transaction)? {
        func isCycleApart(_ earlier: Transaction, _ later: Transaction) -> Bool {
            let gap = calendar.dateComponents(
                [.day],
                from: calendar.startOfDay(for: earlier.displayDate),
                to: calendar.startOfDay(for: later.displayDate)
            ).day ?? 0
            return gap >= Self.minimumCycleGapDays(for: commitment.cadence)
        }
        func fits(_ charge: Transaction) -> Bool {
            RecurringPaymentMatcher.fitsExpectedAmount(charge, of: commitment)
        }

        // Bucht der Händler höchstens einmal je Turnus und wieder zum Termin,
        // ist es das Abo, auch wenn eine der beiden Abbuchungen nicht mehr
        // zum erwarteten Betrag passt: Genau das ist ein Preissprung. Bei
        // Händlern mit weiteren Käufen bliebe offen, was das Abo ist.
        let series = charges.filter { $0.originalCurrency == charges.last?.originalCurrency }
        if let latest = series.last, let previous = series.dropLast().last,
           fits(latest) || fits(previous),
           zip(series, series.dropFirst()).allSatisfy(isCycleApart) {
            var rhythm = commitment
            rhythm.nextExpectedDate = previous.displayDate
            if RecurringScheduleService().isNearOccurrence(latest.displayDate, of: rhythm, calendar: calendar) {
                return (previous, latest)
            }
        }

        // Sonst nur Abbuchungen, die zum erwarteten Betrag passen.
        let payments = charges.filter(fits)
        guard let latest = payments.last, let previous = payments.dropLast().last(where: {
            $0.originalCurrency == latest.originalCurrency && isCycleApart($0, latest)
        }) else { return nil }
        return (previous, latest)
    }

    private static func minimumCycleGapDays(for cadence: RecurringCommitment.Cadence) -> Int {
        switch cadence {
        case .weekly: 5
        case .monthly: 20
        case .quarterly: 60
        case .yearly: 300
        }
    }

    // MARK: - Doppelte Abbuchung

    private func duplicates(expenses: [Transaction], recentStart: Date, calendar: Calendar) -> [SpendingInsight] {
        let recent = expenses.filter { $0.displayDate >= recentStart }
        let groups = Dictionary(grouping: recent) { txn in
            "\(txn.accountID.uuidString)|\(txn.amount.currency.rawValue)|\(txn.amount.amount)|\(CategoryRuleEngine.normalizedKey(txn.effectiveMerchantName))"
        }
        var result: [SpendingInsight] = []
        for (_, rows) in groups where rows.count >= 2 {
            let sorted = rows.sorted { $0.displayDate < $1.displayDate }
            for (first, second) in zip(sorted, sorted.dropFirst()) {
                let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: first.displayDate), to: calendar.startOfDay(for: second.displayDate)).day ?? 99
                guard days <= duplicateWindowDays else { continue }
                result.append(SpendingInsight(
                    kind: .possibleDuplicate,
                    id: "duplicate-\(first.id.uuidString)-\(second.id.uuidString)",
                    title: String(localized: "Doppelte Abbuchung bei \(second.effectiveMerchantName)?"),
                    detail: String(localized: "Zweimal \(Self.format(abs(second.amount.amount), second.amount.currency)) innerhalb von \(days + 1) Tagen. Falls es kein zweiter Einkauf war, bei der Bank nachfragen."),
                    transactionIDs: [first.id, second.id],
                    weight: 4
                ))
            }
        }
        return result
    }

    // MARK: - Ungewöhnlich hoch

    private func unusual(expenses: [Transaction], recentStart: Date) -> [SpendingInsight] {
        let byMerchant = Dictionary(grouping: expenses) { txn in
            "\(txn.amount.currency.rawValue)|\(CategoryRuleEngine.normalizedKey(txn.effectiveMerchantName))"
        }
        var result: [SpendingInsight] = []
        for (_, rows) in byMerchant {
            let history = rows.filter { $0.displayDate < recentStart }.map { abs($0.amount.amount) }.sorted()
            guard history.count >= 5 else { continue }
            let median = history[history.count / 2]
            for txn in rows where txn.displayDate >= recentStart {
                let amount = abs(txn.amount.amount)
                guard amount >= unusualMinimum, amount > median * unusualFactor else { continue }
                result.append(SpendingInsight(
                    kind: .unusuallyHigh,
                    id: "unusual-\(txn.id.uuidString)",
                    title: String(localized: "Ungewöhnlich hoher Betrag bei \(txn.effectiveMerchantName)"),
                    detail: String(localized: "\(Self.format(amount, txn.amount.currency)), sonst meist um \(Self.format(median, txn.amount.currency))."),
                    transactionIDs: [txn.id],
                    weight: 2
                ))
            }
        }
        return result
    }

    private static func format(_ value: Decimal, _ currency: CurrencyCode) -> String {
        value.formatted(.currency(code: currency.rawValue))
    }
}
