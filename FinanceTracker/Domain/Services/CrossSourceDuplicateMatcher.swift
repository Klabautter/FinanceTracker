import Foundation

/// Erkennt eine Buchung, die auf demselben Konto schon aus einer anderen
/// Quelle vorliegt, z. B. erst als PDF-Auszug und später als CSV-Export
/// derselben Karte importiert.
///
/// Die Quellen beschreiben dieselbe Zahlung unterschiedlich: Das Datum kann
/// Zahlungs- oder Buchungstag sein, der Händlertext ist mal gekürzt, mal
/// vollständig. Verglichen werden deshalb Konto, Währung und exakter Betrag,
/// ein Datum in wenigen Tagen Abstand und ein ähnlicher Händlertext.
struct CrossSourceDuplicateMatcher: Sendable {
    static let dateTolerance: TimeInterval = 3 * 24 * 3600

    /// Die zeitlich nächste passende Buchung; `nil`, wenn keine passt. Welche
    /// Buchungen überhaupt in Frage kommen (andere Quelle oder anderes
    /// Dateiformat), entscheidet der Aufrufer.
    func match(_ incoming: Transaction, among candidates: [Transaction],
               compatible: (Transaction) -> Bool = { _ in true }) -> Transaction? {
        candidates
            .filter { candidate in
                candidate.accountID == incoming.accountID
                    && candidate.status.isEffective
                    && candidate.amount.currency == incoming.amount.currency
                    && candidate.amount.amount == incoming.amount.amount
                    && distance(candidate, incoming) <= Self.dateTolerance
                    && merchantsAreSimilar(candidate, incoming)
                    && compatible(candidate)
            }
            .min { distance($0, incoming) < distance($1, incoming) }
    }

    private func distance(_ lhs: Transaction, _ rhs: Transaction) -> TimeInterval {
        abs(lhs.displayDate.timeIntervalSince(rhs.displayDate))
    }

    /// Gleich, enthalten oder mindestens ein gemeinsames Namenswort, wobei
    /// ein Wort auch Anfang des anderen sein darf („MCDONALDS 155“ und
    /// „McDonald's Wien“ teilen „MCDONALD“). Zahlen wie Filialnummern zählen
    /// nicht.
    private func merchantsAreSimilar(_ lhs: Transaction, _ rhs: Transaction) -> Bool {
        let left = CategoryRuleEngine.normalizedKey(merchantText(lhs))
        let right = CategoryRuleEngine.normalizedKey(merchantText(rhs))
        guard !left.isEmpty, !right.isEmpty else { return true }
        // Enthalten nur als ganze Wörter: „REWE“ steckt nicht in „BREWERY“.
        if CategoryRuleEngine.containsTokenSequence(left, right)
            || CategoryRuleEngine.containsTokenSequence(right, left) { return true }
        let rightWords = words(right)
        return words(left).contains { word in
            rightWords.contains { $0.hasPrefix(word) || word.hasPrefix($0) }
        }
    }

    /// Kartenauszüge hängen Ort, Originalbetrag und Kartenendziffern an. Die
    /// gemeinsamen Wörter dieser Zusätze machen zwei Händler nicht ähnlich.
    private func merchantText(_ row: Transaction) -> String {
        var text = row.rawMerchantName ?? row.rawDescription ?? ""
        for marker in Self.metadataMarkers {
            if let range = text.range(of: marker, options: .caseInsensitive) {
                let prefix = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty { text = prefix }
            }
        }
        return text
    }

    private static let metadataMarkers = ["Location:", "Original:", "Card ending"]

    private func words(_ key: String) -> [String] {
        key.split(separator: " ")
            .map(String.init)
            .filter { $0.count >= 4 && !$0.allSatisfy(\.isNumber) }
    }
}
