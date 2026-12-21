import Foundation

/// Eine Vormerkung kann durch die Überschrift eines ganzen Abschnitts
/// ausgewiesen sein. Der Abschnitt endet erst bei der nächsten Überschrift.
enum StatementSection {
    case activity, pending

    init?(title: String) {
        guard title.utf8.count <= 80 else { return nil }
        switch CSVDetection.comparisonKey(title) {
        case "pending transactions", "pending card transactions", "pending authorizations",
             "pending authorisations", "pending card payments", "pending payments",
             "vorgemerkte umsatze", "vorgemerkte umsaetze", "ausstehende transaktionen",
             "vorgemerkte buchungen", "vorgemerkte kartenzahlungen":
            self = .pending
        case "activity", "account activity", "booked transactions", "settled transactions",
             "completed transactions", "posted transactions", "gebuchte umsatze",
             "gebuchte umsaetze", "gebuchte transaktionen", "abgerechnete kartenzahlungen":
            self = .activity
        default: return nil
        }
    }

    init?(row: [String]) {
        guard let first = row.first, first.first?.isNumber == false,
              row.dropFirst().allSatisfy({ $0.allSatisfy(\.isWhitespace) }) else { return nil }
        self.init(title: first)
    }
}

/// Eine Tabelle pro Importvorgang. Gleichlautende Spalten bleiben für die
/// manuelle Zuordnung getrennt. Auch ohne Mapping bleiben alle Zeilen erhalten.
struct StatementTable: Sendable {
    let document: CSVDocument
    let mapping: GenericCSVMapping?
    let headerless: Bool
    var pendingRows = IndexSet()
    private(set) var accountLast4: String?
    private(set) var mixedAccounts = false

    /// Manche Kartenexporte enthalten nur die Endziffern in einer eigenen
    /// Spalte. Eine Kartennummer ist keine Kontonummer.
    var cardSuffixColumn: String? {
        let keys = ["card", "card ending", "card last 4", "card last4", "karte"]
        let columns = document.headers.filter { keys.contains(CSVDetection.comparisonKey($0)) }
        return columns.count == 1 ? columns.first : nil
    }

    static func locate(in rows: [[String]]) -> Self? {
        let search = rows.indices.prefix(100)
        // Ein valider Tabellenkopf hat Vorrang vor zufälligen Daten im Vorspann.
        for index in search where rows[index].count >= 2 {
            let names = rows[index].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let sample = CSVDocument(headers: names, records: Array(rows.dropFirst(index + 1).prefix(25)))
            guard var mapping = GenericCSVMapping.detect(in: sample) else { continue }
            let keys = names.map(CSVDetection.comparisonKey)
            let unique = uniqueNames(names)
            let required = [mapping.dateColumn, mapping.amountColumn, mapping.debitColumn,
                            mapping.creditColumn, mapping.signColumn, mapping.statusColumn].compactMap { $0 }
            // Zwei gleichrangige Beträge in unterschiedlichen Währungen
            // sind keine eindeutige Kontospalte. Original-/Fremdbeträge sind
            // dagegen ausdrücklich als Zusatzbeträge gekennzeichnet.
            let amountKeys = ["amount", "betrag", "umsatz"]
            let competing = keys.filter { key in
                let tokens = key.split(separator: " ").filter { CSVMoneyParser.columnCurrency(String($0)) == nil }
                return amountKeys.contains(tokens.joined(separator: " "))
            }
            let conflicting = competing.count > 1 || required.contains { name in
                !name.isEmpty && keys.filter { $0 == CSVDetection.comparisonKey(name) }.count > 1
            }
            if let currency = mapping.currencyColumn {
                let indices = keys.indices.filter { keys[$0] == CSVDetection.comparisonKey(currency) }
                if indices.count > 1 {
                    // Einige Banken führen zu Saldo und Betrag je eine Währung.
                    guard let amount = names.firstIndex(of: mapping.amountColumn), indices.contains(amount + 1),
                          mapping.balanceColumn != nil else {
                        return make(rows, start: index + 1, names: names, mapping: nil)
                    }
                    mapping.currencyColumn = unique[amount + 1]
                }
            }
            // Ein Datenfehler in der ersten Zeile darf die Suche nicht zur
            // nächsten Überschrift springen lassen.
            let evidence = sample.records.contains { record in
                record.count == names.count && [mapping.dateColumn, mapping.fallbackDateColumn].compactMap { $0 }.contains {
                    CSVDateParser.parse(sample.value($0, in: record)) != nil
                }
            }
            guard mapping.matchesData(in: sample) || evidence else { continue }
            // Ein am Seitenwechsel wiederholter Kopf kann der erste lesbare
            // sein. Buchungen davor mit derselben Spaltenlage mitnehmen.
            let start = rows[..<index].firstIndex { record in
                guard record.count == names.count,
                      let date = sample.value(mapping.dateColumn, in: record), isDate(date) else { return false }
                return [mapping.amountColumn, mapping.debitColumn, mapping.creditColumn].compactMap { $0 }
                    .contains { CSVMoneyParser.parse(sample.value($0, in: record)) != nil }
            } ?? (index + 1)
            return make(rows, start: start, names: names, mapping: conflicting ? nil : mapping)
        }

        // Bei einer neutral beschrifteten oder kopflosen Tabelle bestimmt die
        // erste Datumszeile den Anfang. Niemals jede Datenzeile nacheinander
        // als Kopf versuchen, bis nur noch ein passender Rest übrig ist.
        guard let first = search.first(where: { row in
            rows[row].count >= 2 && rows[row].contains(where: isDate)
        }) else { return nil }
        let width = rows[first].count
        let previous = first > 0 && rows[first - 1].count == width ? rows[first - 1] : nil
        let hasHeader = previous?.contains(where: { cell in
            cell.contains(where: \.isLetter) && !isDate(cell)
        }) == true && previous?.contains(where: { CSVMoneyParser.parse($0) != nil }) == false
        let names = hasHeader ? (previous ?? []) : (1...width).map { String(localized: "Spalte \($0)") }
        let start = hasHeader ? first : (rows[..<first].lastIndex { $0.count != width }.map { $0 + 1 } ?? 0)
        let sample = CSVDocument(headers: uniqueNames(names), records: Array(rows.dropFirst(first).prefix(25)))
        let mapping = GenericCSVMapping.inferFromContent(in: sample)
        return make(rows, start: start, names: names, mapping: mapping, headerless: !hasHeader)
    }

    private static func isDate(_ value: String) -> Bool {
        CSVDateParser.parse(value) != nil || (value.contains("/") && CSVDateParser.parse(value, monthFirst: true) != nil)
    }

    private static func make(_ rows: [[String]], start: Int, names: [String],
                             mapping: GenericCSVMapping?, headerless: Bool = false) -> Self {
        var records: [[String]] = []
        records.reserveCapacity(rows.count - start)
        var pendingRows = IndexSet()
        var section = rows.prefix(start).reversed().lazy.compactMap(StatementSection.init(row:)).first
        var order: [Int]?
        let unique = Set(names).count == names.count
        for row in rows.dropFirst(start) {
            if row.allSatisfy({ $0.isEmpty || $0.allSatisfy(\.isWhitespace) }) { continue }
            if let heading = StatementSection(row: row) {
                section = heading
                continue
            }
            if !headerless, row.count == names.count {
                if row == names { order = nil; continue }
                // Ein zweiter Abschnitt kann dieselben Spalten umstellen.
                if unique, let first = names.first, row.contains(first), Set(row) == Set(names) {
                    order = names.compactMap { row.firstIndex(of: $0) }
                    continue
                }
            }
            if section == .pending { pendingRows.insert(records.count) }
            if let order {
                let reordered = order.map { $0 < row.count ? row[$0] : "" }
                records.append(reordered + row.dropFirst(order.count))
            } else {
                records.append(row)
            }
        }
        var result = Self(document: CSVDocument(headers: uniqueNames(names), records: records),
                          mapping: mapping, headerless: headerless, pendingRows: pendingRows)
        // „Account number“ steht z. B. auch für das Konto der Gegenseite.
        // Nur eine ausdrücklich dem eigenen Konto zugeordnete Spalte zählt.
        let keys = names.map(CSVDetection.comparisonKey)
        let own = ["auftragskonto", "eigene iban", "iban auftragskonto", "iban des kontos",
                   "eigene kontonummer", "own account number", "own iban", "account iban"]
        if let index = keys.firstIndex(where: { own.contains($0) })
            ?? (keys.contains("counterparty") ? keys.firstIndex(of: "account") : nil) {
            var identifier: String?
            for record in records where index < record.count {
                let value = record[index].uppercased().filter { $0.isLetter || $0.isNumber }
                guard !value.isEmpty else { continue }
                if let identifier, identifier != value {
                    result.mixedAccounts = true
                    return result
                }
                identifier = value
            }
            if let tail = identifier?.suffix(4), tail.count == 4, tail.allSatisfy(\.isNumber) {
                result.accountLast4 = String(tail)
            }
        }
        return result
    }

    private static func uniqueNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.enumerated().map { index, name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var key = trimmed.isEmpty ? String(localized: "Spalte \(index + 1)") : trimmed
            while !seen.insert(key.lowercased()).inserted { key += " [\(index + 1)]" }
            return key
        }
    }
}
