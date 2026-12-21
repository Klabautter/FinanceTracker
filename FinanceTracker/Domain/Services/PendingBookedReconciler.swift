import Foundation

struct PendingBookedReconciler: Sendable {
    static let defaultDateTolerance: TimeInterval = 7 * 24 * 3600
    static let amountTolerance = Decimal(string: "0.01")!

    /// - Parameter includingCancelled: Auch Vormerkungen, die ein Bankabruf
    ///   storniert hat, weil die Bank sie nicht mehr meldete, kommen als Ziel
    ///   in Frage. Bucht die Bank den Umsatz doch noch, wird dieselbe Zeile
    ///   gebucht und Kategorie, Notiz und Belege bleiben. Vorgemerkte Zeilen
    ///   haben Vorrang vor stornierten.
    func findTarget(
        for incoming: Transaction,
        among candidates: [Transaction],
        includingCancelled: Bool = false,
        requireCompatibleIDs: Bool = false
    ) -> Transaction? {
        guard incoming.status != .pending else { return nil }
        if let pending = match(incoming, among: candidates, status: .pending, requireCompatibleIDs: requireCompatibleIDs) { return pending }
        return includingCancelled ? match(incoming, among: candidates, status: .cancelled, requireCompatibleIDs: requireCompatibleIDs) : nil
    }

    /// Wählt unter allen zulässigen Kandidaten den nächsten (Regel 21:
    /// Reconciliation, kein „erster Treffer"). Rangfolge:
    /// 1. Händler bestätigt ähnlich vor Händler unbekannt (leer). Ein leerer
    ///    Händler ist KEIN positives Signal: Er schließt nicht aus, zählt
    ///    aber nie mehr als ein bestätigter Händler und verlangt einen
    ///    exakt gleichen Betrag.
    /// 2. Kleinster Datumsabstand.
    /// 3. Kleinste Betragsdifferenz.
    /// 4. Stabiler Gleichstand: frühere Vormerkung, dann ID. Gleiche
    ///    Vormerkungen werden so unabhängig von der Eingabereihenfolge 1:1
    ///    gepaart (der Aufrufer entfernt gepaarte Ziele aus der Liste).
    private func match(
        _ incoming: Transaction,
        among candidates: [Transaction],
        status: TransactionStatus,
        requireCompatibleIDs: Bool
    ) -> Transaction? {
        var best: (candidate: Transaction, key: RankKey)?
        for candidate in candidates {
            // Bei Dateien mit festen Buchungs-IDs darf die Ähnlichkeit
            // zweier Käufe eine abweichende Kennung nicht überstimmen.
            if requireCompatibleIDs, let id = incoming.externalID, let other = candidate.externalID, id != other { continue }
            guard let key = rank(candidate, for: incoming, status: status) else { continue }
            if let current = best, !(key < current.key) { continue }
            best = (candidate, key)
        }
        return best?.candidate
    }

    private struct RankKey: Comparable {
        /// 0 = Händler bestätigt ähnlich, 1 = Händler unbekannt.
        let merchantRank: Int
        let dateDistance: TimeInterval
        let amountDifference: Decimal
        let candidateDate: Date
        let candidateID: String

        static func < (lhs: RankKey, rhs: RankKey) -> Bool {
            if lhs.merchantRank != rhs.merchantRank { return lhs.merchantRank < rhs.merchantRank }
            if lhs.dateDistance != rhs.dateDistance { return lhs.dateDistance < rhs.dateDistance }
            if lhs.amountDifference != rhs.amountDifference { return lhs.amountDifference < rhs.amountDifference }
            if lhs.candidateDate != rhs.candidateDate { return lhs.candidateDate < rhs.candidateDate }
            return lhs.candidateID < rhs.candidateID
        }
    }

    /// `nil` = Kandidat kommt nicht in Frage.
    private func rank(
        _ candidate: Transaction,
        for incoming: Transaction,
        status: TransactionStatus
    ) -> RankKey? {
        guard candidate.status == status else { return nil }
        guard candidate.accountID == incoming.accountID else { return nil }
        guard candidate.source == incoming.source else { return nil }
        guard candidate.amount.currency == incoming.amount.currency else { return nil }
        // Eine Erstattung ist nicht die Buchung einer vorgemerkten Zahlung.
        guard candidate.amount.isNegative == incoming.amount.isNegative else { return nil }

        let candidateAbs = abs(candidate.amount.amount)
        let incomingAbs = abs(incoming.amount.amount)
        let difference = candidateAbs > incomingAbs ? candidateAbs - incomingAbs : incomingAbs - candidateAbs
        guard difference <= Self.amountTolerance else { return nil }

        let distance = abs(candidate.displayDate.timeIntervalSince(incoming.displayDate))
        guard distance <= Self.defaultDateTolerance else { return nil }

        let merchantRank: Int
        switch merchantSimilarity(Self.merchantText(candidate), Self.merchantText(incoming)) {
        case .similar:
            merchantRank = 0
        case .unknown:
            // Ohne Händler-Signal nur bei exakt gleichem Betrag.
            guard difference == 0 else { return nil }
            merchantRank = 1
        case .different:
            return nil
        }

        return RankKey(
            merchantRank: merchantRank,
            dateDistance: distance,
            amountDifference: difference,
            candidateDate: candidate.displayDate,
            candidateID: candidate.id.uuidString
        )
    }

    /// Händlertext ohne den Anzeige-Platzhalter von `effectiveMerchantName`
    /// („Unbekannt"): Fehlt jeder Händler, ist er unbekannt, nicht gleich.
    private static func merchantText(_ transaction: Transaction) -> String {
        transaction.merchantDisplayName ?? transaction.rawMerchantName ?? transaction.rawDescription ?? ""
    }

    private enum MerchantSimilarity {
        case similar, unknown, different
    }

    private func merchantSimilarity(_ lhs: String, _ rhs: String) -> MerchantSimilarity {
        let left = CategoryRuleEngine.normalizedKey(lhs)
        let right = CategoryRuleEngine.normalizedKey(rhs)
        guard !left.isEmpty, !right.isEmpty else { return .unknown }
        return left.contains(right) || right.contains(left) ? .similar : .different
    }
}
