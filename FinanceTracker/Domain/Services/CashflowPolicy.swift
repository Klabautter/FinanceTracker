import Foundation

enum CashflowContribution: Sendable, Hashable {
    case spending(Decimal)
    case income(Decimal)
    case neutral
}

struct CashflowPolicy: Sendable {
    static let shared = CashflowPolicy()

    func isExcluded(_ transaction: Transaction) -> Bool {
        transaction.excludedFromAnalytics
    }

    func contribution(for transaction: Transaction) -> CashflowContribution {
        let magnitude = abs(transaction.amount.amount)

        switch transaction.kind {
        case .purchase, .fee:
            // Vorzeichen entscheidet (wie beim Import, `TransactionTypeMeaning
            // .agrees(withSignOf:)`): Eine Gutschrift mit Typ Kauf/Gebühr ist
            // eine Rückbuchung und mindert Ausgaben wie eine Erstattung, statt
            // sie zu erhöhen. Summen, Aufschlüsselungen und Budgets folgen
            // damit derselben Richtung (Regel 28).
            return .spending(-transaction.amount.amount)

        case .refund, .cashback:
            return .spending(-magnitude)

        case .income:
            return .income(transaction.amount.amount)

        case .transfer:
            return .neutral

        case .unknown:
            if transaction.amount.isNegative {
                return .spending(magnitude)
            }
            return .income(transaction.amount.amount)
        }
    }

    /// Typen, die der Nutzer einer Buchung von Hand geben kann, ohne dass
    /// Vorzeichen und Typ sich widersprechen: Ein Zahlungseingang als
    /// „Ausgabe" zählte seinen Betrag als Ausgabe, eine Belastung als
    /// „Einnahme" als negative Einnahme. Transfer ist immer möglich.
    func manualKindOptions(for amount: Money) -> [TransactionKind] {
        amount.isNegative ? [.purchase, .transfer] : [.income, .refund, .transfer]
    }

    /// Vorzeichenbehafteter Ausgabenbeitrag für Kategorie-, Händler- und
    /// Tagesaufschlüsselungen (Regel 28): exakt `contribution(for:)`, also
    /// netto nach Erstattungen und Cashback (negativ), wie `totalSpending`
    /// und `BudgetContributionCalculator`. `nil` für Einnahmen und Transfers.
    func netSpendingContribution(_ transaction: Transaction) -> Decimal? {
        if case .spending(let delta) = contribution(for: transaction) { return delta }
        return nil
    }

    /// Konsumtive Belastung (Kauf/Gebühr/unbekannte Belastung) ohne
    /// Erstattungen und Rückbuchungen (Gutschrift mit Typ Kauf/Gebühr
    /// mindert wie eine Erstattung, siehe `contribution(for:)`): Grundlage für die Prüfliste unkategorisierter Ausgaben
    /// und Zeilenlisten. Für Beträge in Aufschlüsselungen gilt
    /// `netSpendingContribution(_:)`.
    func countsTowardBreakdowns(_ transaction: Transaction) -> Bool {
        switch transaction.kind {
        case .purchase, .fee:
            return transaction.amount.isNegative
        case .unknown:
            return transaction.amount.isNegative
        case .refund, .cashback, .income, .transfer:
            return false
        }
    }

    func isRelevantForAnalytics(_ transaction: Transaction, baseCurrency: CurrencyCode) -> Bool {
        transaction.status.isEffective
    }
}
