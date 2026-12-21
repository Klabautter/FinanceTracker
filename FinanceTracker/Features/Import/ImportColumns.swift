import Foundation

/// Gemeinsame Anzeige für die kurze Vorschau und die durchsuchbare Liste.
/// Im Suchtext stehen nur sichtbare Felder, keine Beträge oder Rohdaten.
enum ImportPreviewPresentation {
    static func updateNotes(for updates: [Transaction], mutations: [ImportMutation]) -> [UUID: String] {
        guard !updates.isEmpty else { return [:] }
        var previous: [UUID: TransactionSnapshot] = [:]
        for mutation in mutations where mutation.previousSnapshot != nil {
            previous[mutation.transactionID] = mutation.previousSnapshot
        }
        var notes: [UUID: String] = [:]
        for row in updates {
            guard let before = previous[row.id] else { continue }
            if let old = TransactionStatus(rawValue: before.statusRaw), old != row.status {
                notes[row.id] = String(localized: "Zuvor „\(old.displayName)“")
            } else if let old = before.bookedAt, let day = row.bookedAt,
                      !Calendar.current.isDate(day, inSameDayAs: old) {
                notes[row.id] = String(localized: "Bisheriger Buchungstag \(AppDateFormatter.day(old))")
            }
        }
        return notes
    }

    static func title(for row: Transaction) -> String {
        // Kartenauszüge enthalten bisweilen Ort, Kartennummern-Endung und
        // Fremdbetrag im selben Textfeld. Der Betrag steht separat in MoneyText
        // und darf im Modus „Beträge verbergen“ nicht im Titel auftauchen.
        var name = row.effectiveMerchantName
        if row.originalAmount != nil {
            for label in [" Original:", " Location:", " Card ending "] {
                if let range = name.range(of: label, options: .caseInsensitive) {
                    name = String(name[..<range.lowerBound])
                }
            }
        }
        return name
    }

    @concurrent
    static func search(_ query: String, in rows: [Transaction]) async throws -> [Transaction] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return rows }
        var result: [Transaction] = []
        var days: [Date: String] = [:]
        let calendar = Calendar.current
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let day = calendar.startOfDay(for: row.displayDate)
            if days[day] == nil { days[day] = AppDateFormatter.day(row.displayDate) }
            let text = title(for: row) + " " + (days[day] ?? "")
            if words.allSatisfy({ text.localizedStandardContains($0) }) { result.append(row) }
        }
        return result
    }
}

/// Ansichtsdaten für die einmalige Auswahl. Die Zuordnung wird nie über
/// einen Kontowechsel oder eine neu geöffnete Datei hinweg übernommen.
struct ImportColumns: Identifiable {
    struct Column: Identifiable, Hashable {
        let id: String
        let position: Int
        let example: String
    }

    let id = UUID()
    let columns: [Column]
    var mapping: GenericCSVMapping
    var separateAmounts: Bool
    let headerless: Bool

    init(table: StatementTable, selected: GenericCSVMapping?) {
        let document = table.document
        columns = document.headers.enumerated().map { index, name in
            let sample = document.records.prefix(8).compactMap { row -> String? in
                guard index < row.count else { return nil }
                let text = row[index].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : String(text.prefix(42))
            }.prefix(2).joined(separator: " · ")
            return Column(id: name, position: index + 1, example: sample)
        }
        mapping = selected ?? table.mapping ?? GenericCSVMapping(dateColumn: "", amountColumn: "")
        separateAmounts = mapping.debitColumn != nil || mapping.creditColumn != nil
        headerless = table.headerless
    }

    var validated: GenericCSVMapping? {
        var result = mapping
        guard !result.dateColumn.isEmpty else { return nil }
        if separateAmounts {
            guard result.debitColumn != nil || result.creditColumn != nil else { return nil }
            result.amountColumn = ""
            result.signColumn = nil
        } else {
            guard !result.amountColumn.isEmpty else { return nil }
            result.controlAmountColumn = nil
            result.debitColumn = nil
            result.creditColumn = nil
        }
        let used = result.roles.map(\.column)
        guard Set(used).count == used.count, Set(used).isSubset(of: Set(columns.map(\.id))) else { return nil }
        return result
    }
}

struct ImportDateOption: Identifiable {
    let monthFirst: Bool
    let day: Date
    var id: Bool { monthFirst }

    static func choices(for example: String) -> [Self] {
        [false, true].compactMap { us in
            CSVDateParser.parse(example, monthFirst: us).map { Self(monthFirst: us, day: $0) }
        }
    }
}

enum ImportNumberChoice {
    struct Reading: Equatable {
        /// Ausgeschriebene Zahl dieser Lesart.
        let text: String
        /// Dezimaltrenner, mit dem die Datei dann gelesen wird.
        let decimalSeparator: Character
    }

    /// Beide Lesarten eines Betrags mit genau einem Trenner vor drei Ziffern.
    /// Steht im Betrag ein Punkt, ist er in der Tausender-Lesart das
    /// Gruppenzeichen (Dezimaltrenner also das Komma) und umgekehrt.
    nonisolated static func readings(of example: String, locale: Locale = .current) -> (asThousands: Reading, asDecimal: Reading) {
        let separator: Character = example.contains(",") ? "," : "."
        let other: Character = separator == "," ? "." : ","
        func spelled(_ decimalSeparator: Character) -> String {
            guard let value = CSVMoneyParser.parse(example, decimalSeparator: decimalSeparator).map(abs) else {
                return String(localized: "Betrag konnte nicht erkannt werden")
            }
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .spellOut
            return formatter.string(from: value as NSDecimalNumber) ?? "\(value)"
        }
        return (
            Reading(text: spelled(other), decimalSeparator: other),
            Reading(text: spelled(separator), decimalSeparator: separator)
        )
    }
}
