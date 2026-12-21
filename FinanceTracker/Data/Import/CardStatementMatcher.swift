import Foundation

/// Ein Kartenexport führt häufig den Händlerbetrag als Hauptbetrag, der
/// Kontoauszug dagegen die Abrechnung und den ausdrücklich genannten
/// Originalbetrag. Die Zuordnung gilt nur für Dateiimporte auf demselben Konto.
struct CardStatementMatcher {
    private struct Key: Hashable {
        let accountID: UUID
        let day: Date
        let original: Money
        let debit: Bool

        init?(_ row: Transaction) {
            guard row.status == .booked, row.kind == .purchase || row.kind == .refund,
                  row.amount.amount != 0, row.amount.isNegative == (row.kind == .purchase),
                  TransactionSource.genericCSV.filterQuerySources.contains(row.source),
                  let booked = row.bookedAt, let amount = row.originalAmount, amount != 0,
                  let currency = row.originalCurrency else { return nil }
            if row.amount.currency == currency, abs(row.amount.amount) != abs(amount) { return nil }
            accountID = row.accountID
            day = CardStatementMatcher.utc.startOfDay(for: booked)
            original = Money(amount: abs(amount), currency: currency)
            debit = row.amount.isNegative
        }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()
    private var byOriginal: [Key: [Transaction]] = [:]
    init(candidates: [Transaction]) {
        for row in candidates {
            if let key = Key(row) { byOriginal[key, default: []].append(row) }
        }
    }

    /// Keine Kursrechnung, keine Toleranz bei Datum oder Betrag. Eine Seite
    /// muss den Originalbetrag selbst buchen, die andere eine Kartenabrechnung
    /// sein. Mehrere plausible Treffer bleiben zur Prüfung getrennt.
    func matchOriginal(_ row: Transaction, excluding used: Set<UUID>) -> Transaction? {
        guard !byOriginal.isEmpty, let key = Key(row), let group = byOriginal[key] else { return nil }
        var match: Transaction?
        for other in group where !used.contains(other.id) && row.amount.currency != other.amount.currency {
            let statement = row.amount.currency == key.original.currency ? other : row
            guard statement.amount.currency != key.original.currency,
                  row.amount.currency == key.original.currency || other.amount.currency == key.original.currency,
                  Self.ending(statement) != nil,
                  Self.compatibleCards(row, other),
                  Self.sameMerchant(row, other) else { continue }
            if let a = row.externalID, let b = other.externalID, a != b { continue }
            guard match == nil else { return nil }
            match = other
        }
        return match
    }

    /// Für unterschiedliche PDF-Layouts reicht eine freie Kundenreferenz
    /// allein nicht. Zusätzlich müssen Karte und Buchungsdaten übereinstimmen.
    static func sameCardReference(_ row: Transaction, _ other: Transaction) -> Bool {
        guard row.accountID == other.accountID, row.source == other.source, row.amount == other.amount,
              TransactionSource.genericCSV.filterQuerySources.contains(row.source),
              row.status == .booked, other.status == .booked, let day = row.bookedAt, let prior = other.bookedAt,
              utc.isDate(day, inSameDayAs: prior), let id = row.externalID, UUID(uuidString: id) != nil,
              id == other.externalID, let suffix = ending(row), ending(other) == suffix else { return false }
        return sameMerchant(row, other)
    }

    /// Für den allgemeinen Quellenabgleich (gleicher Betrag in derselben
    /// Währung): Stammt eine Seite erkennbar aus einem Kartenauszug und sind
    /// beide Dateiimporte, gelten dieselben strengen Merkmale wie beim
    /// Originalbetrag. Fehlt dem Altbestand ein Merkmal, entscheidet der Rest;
    /// ein ausdrücklich abweichendes Merkmal verhindert die Zuordnung immer.
    static func compatiblePayment(_ row: Transaction, _ other: Transaction) -> Bool {
        guard row.status.isEffective, other.status.isEffective, compatibleCards(row, other) else { return false }
        if let a = row.originalAmount, let b = other.originalAmount, abs(a) != abs(b) { return false }
        if let a = row.originalCurrency, let b = other.originalCurrency, a != b { return false }
        let files = TransactionSource.genericCSV.filterQuerySources
        guard files.contains(row.source), files.contains(other.source),
              ending(row) != nil || ending(other) != nil else { return true }
        // Vorgemerkt vorhanden, jetzt gebucht ist Reconciliation (#21).
        guard row.status == other.status || (other.status == .pending && row.status == .booked),
              sameMerchant(row, other) else { return false }
        guard row.status == other.status else { return true }
        guard row.status == .booked else { return true }
        guard let day = row.bookedAt, let prior = other.bookedAt else { return false }
        return utc.isDate(day, inSameDayAs: prior)
    }

    static func compatibleCards(_ row: Transaction, _ other: Transaction) -> Bool {
        guard let a = ending(row), let b = ending(other) else { return true }
        return a == b
    }

    static func ending(_ row: Transaction) -> String? {
        guard let text = row.rawDescription,
              let match = text.firstMatch(of: #/(?i)\bcard ending(?: in)?\s+([0-9]{4})\b/#) else { return nil }
        return String(match.1)
    }

    private static func sameMerchant(_ lhs: Transaction, _ rhs: Transaction) -> Bool {
        func words(_ row: Transaction) -> [Substring] {
            var text = row.rawMerchantName ?? row.rawDescription ?? ""
            for label in ["Location:", "Original:", "Card ending"] {
                if let range = text.range(of: label, options: .caseInsensitive) {
                    text = String(text[..<range.lowerBound])
                }
            }
            return CategoryRuleEngine.normalizedKey(text).split(separator: " ")
        }
        // Satzzeichen und Worttrennungen können wechseln. Kurze Länderpräfixe
        // oder angehängte Filialnummern zulassen, aber keine Teilwörter.
        let a = words(lhs), b = words(rhs)
        let left = a.joined(), right = b.joined()
        let (name, full) = left.count <= right.count ? (left, b) : (right, a)
        guard name.count >= 4, name.contains(where: \.isLetter) else { return false }
        if left == right { return true }
        if let first = full.first, first.count == 2, first.allSatisfy(\.isLetter),
           full.dropFirst().joined() == name { return true }
        guard let last = full.last, last.count <= 10, last.allSatisfy(\.isNumber) else { return false }
        let rest = full.dropLast()
        if rest.joined() == name { return true }
        guard let place = rest.last, place.count <= 6, place.allSatisfy(\.isLetter) else { return false }
        return rest.dropLast().joined() == name
    }
}
