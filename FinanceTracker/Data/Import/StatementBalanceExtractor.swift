import Foundation

/// Kontostand aus den Kopf- oder Fußzeilen eines Kontoauszugs, z. B.
/// „Kontostand am 30.09.2026  2.415,65 EUR", „Neuer Saldo per 30.09.2026"
/// oder „Closing balance on 30/09/2026  1,234.56".
///
/// Viele Auszüge nennen den Stand nur dort und nicht je Buchung. Gilt mit
/// Datum in derselben Zeile, hinter dem Stichwort; der Stand mit dem
/// jüngsten Datum zählt. Stehen Stichwort, Betrag und Datum untereinander,
/// setzt der PDF-Import sie vorher zu einer Zeile zusammen.
///
/// Ein Endstand ohne Datum („Neuer Saldo 1.234,56", „Closing balance
/// £1,250.40") gilt zum Ende des Auszugszeitraums, wenn der Auszug genau
/// einen Zeitraum nennt („Zeitraum 01.09.2026 - 30.09.2026") und nur einen
/// solchen Betrag; ein datierter Stand hat Vorrang.
///
/// Der Stand behält die Währung, die der Auszug nennt (ohne Angabe die des
/// Kontos). Eine andere Währung als die des Kontos rechnet die Kontenliste
/// sichtbar um, nie still (#19).
/// Nennt der Auszug für diesen Tag verschiedene Beträge, gibt es keinen
/// Stand statt eines geratenen (#17). Verfügbare Beträge (mit Dispo- oder
/// Kreditrahmen) sind kein Guthaben und zählen nicht.
enum StatementBalanceExtractor {
    private static let keywords = [
        "KONTOSTAND", "SALDO", "ENDSALDO", "GUTHABEN AM",
        "CLOSING BALANCE", "ENDING BALANCE", "ACCOUNT BALANCE", "BALANCE ON", "BALANCE AS OF", "BALANCE AT"
    ]
    private static let excluded = ["VERFUGBAR", "VERFUEGBAR", "AVAILABLE", "DISPO", "KREDITRAHMEN", "LIMIT"]
    /// Ohne Datum zählt nur ein ausdrücklicher Endstand.
    private static let closingKeywords = [
        "ENDSALDO", "SCHLUSSSALDO", "NEUER SALDO", "NEUER KONTOSTAND", "ENDSTAND",
        "CLOSING BALANCE", "ENDING BALANCE", "NEW BALANCE"
    ]
    /// Verbindung zweier Daten zu einem Zeitraum.
    private static let rangeConnectors: Set<String> = ["-", "–", "—", "BIS", "BIS ZUM", "TO", "UNTIL", "THROUGH", "AU", "A"]

    private static let datePatterns: [(regex: NSRegularExpression, order: (day: Int, month: Int, year: Int))] = [
        (try! NSRegularExpression(pattern: #"\b(\d{1,2})\.(\d{1,2})\.(\d{4}|\d{2})\b"#), (1, 2, 3)),
        (try! NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})-(\d{2})\b"#), (3, 2, 1)),
        (try! NSRegularExpression(pattern: #"\b(\d{1,2})/(\d{1,2})/(\d{4})\b"#), (1, 2, 3))
    ]
    /// „31 Oct 2026", „1. September 2026", „30 Sept. 2026".
    private static let monthNameDate = try! NSRegularExpression(
        pattern: #"\b(\d{1,2})\.?\s+([A-Za-zÄäÖöÜü]{3,9})\.?\s+(\d{4})\b"#
    )
    private static let monthNames: [String: Int] = [
        "JAN": 1, "FEB": 2, "MAR": 3, "MAE": 3, "MRZ": 3, "APR": 4, "MAY": 5, "MAI": 5, "JUN": 6, "JUL": 7,
        "AUG": 8, "SEP": 9, "OCT": 10, "OKT": 10, "NOV": 11, "DEC": 12, "DEZ": 12
    ]
    /// Betrag mit zwei Nachkommastellen, optional mit Tausendertrennern
    /// und Vorzeichen davor oder dahinter („2.415,65-").
    private static let amountRegex = try! NSRegularExpression(
        pattern: #"(?<![\d.,'’])(?:\(\s*)?[+−-]?\s?[€$£]?\s?[+−-]?(?:\d{1,3}(?:[.,'’\p{Zs}]\d{3})+|\d+)[.,]\d{2}(?![\d.,'’])(?:\s?[+−-])?(?:\s?\))?"#
    )

    private static let openingKeywords = [
        "ANFANGSSALDO", "ANFANGSBESTAND", "ALTER SALDO", "ALTER KONTOSTAND",
        "OPENING BALANCE", "STARTING BALANCE", "BEGINNING BALANCE", "BALANCE BROUGHT FORWARD", "PREVIOUS BALANCE"
    ]

    private static func isOpening(_ text: String) -> Bool {
        openingKeywords.contains(where: text.contains) ||
            (text.contains("KONTOSTAND AM") && text.contains("AUSZUG NR"))
    }

    static func openingBalance(in lines: [String], currency: CurrencyCode) -> Money? {
        var amounts = Set<Money>()
        var dated: [Date: Set<Money>] = [:]
        for line in lines {
            let text = normalized(line)
            // Einige Abrechnungen bezeichnen beide Stände nur mit
            // „Kontostand am“. Nur das Paar an den beiden ausgewiesenen
            // Periodengrenzen belegt, welcher Betrag der Anfangsstand ist.
            if text.trimmingCharacters(in: .whitespaces).hasPrefix("KONTOSTAND AM "),
               !excluded.contains(where: text.contains),
               let match = date(in: line, calendar: .current) {
                let rest = (line as NSString).replacingCharacters(in: match.1, with: " ")
                if let code = statedCurrency(in: rest, default: currency), let value = lastAmount(in: rest) {
                    dated[match.0, default: []].insert(Money(amount: value, currency: code))
                }
            }
            guard isOpening(text), !closingKeywords.contains(where: text.contains),
                  !excluded.contains(where: text.contains) else { continue }
            var rest = line as NSString
            for match in dates(in: line, calendar: .current).reversed() {
                rest = rest.replacingCharacters(in: match.range, with: " ") as NSString
            }
            guard let code = statedCurrency(in: rest as String, default: currency),
                  let value = lastAmount(in: rest as String) else { continue }
            amounts.insert(Money(amount: value, currency: code))
        }
        if dated.count == 2, let period = statementPeriod(in: lines, calendar: .current),
           let first = dated[period.start], let last = dated[period.end],
           last.count == 1, first.first?.currency == last.first?.currency {
            amounts.formUnion(first)
        }
        return amounts.count == 1 ? amounts.first : nil
    }

    static func closingBalance(
        in lines: [String],
        currency: CurrencyCode,
        calendar: Calendar = .current
    ) -> ReportedBalance? {
        var candidates: [(day: Date, amount: Money)] = []
        for line in lines {
            guard !excluded.contains(where: normalized(line).contains),
                  let (day, dateRange) = date(in: line, calendar: calendar) else { continue }
            // Das Stichwort steht vor dem Datum („Kontostand am …"); eine
            // Buchungszeile beginnt mit dem Datum und zählt nicht.
            let beforeDate = normalized((line as NSString).substring(to: dateRange.location))
            guard !isOpening(normalized(line)), keywords.contains(where: beforeDate.contains) else { continue }
            let rest = (line as NSString).replacingCharacters(in: dateRange, with: " ")
            guard let lineCurrency = statedCurrency(in: rest, default: currency),
                  let amount = lastAmount(in: rest) else { continue }
            candidates.append((day, Money(amount: amount, currency: lineCurrency)))
        }
        if candidates.isEmpty,
           let periodEnd = statementPeriod(in: lines, calendar: calendar)?.end,
           let amount = undatedClosingAmount(in: lines, currency: currency, calendar: calendar) {
            candidates.append((periodEnd, amount))
        }
        guard let latest = candidates.map(\.day).max() else { return nil }
        let amounts = Set(candidates.filter { $0.day == latest }.map(\.amount))
        guard amounts.count == 1, let amount = amounts.first,
              let nextDay = calendar.date(byAdding: .day, value: 1, to: latest) else { return nil }
        // Stand zum Ende des Tages: Buchungen dieses Tages stecken schon darin.
        return ReportedBalance(
            amount: amount,
            asOf: nextDay.addingTimeInterval(-1),
            source: .file
        )
    }

    /// Ende des Auszugszeitraums: eine Zeile mit genau zwei Daten, die ein
    /// Bis-Wort oder Strich verbindet, und ohne Betrag. Nennt der Auszug
    /// verschiedene Zeiträume, ist das Ende unklar.
    private static func statementPeriod(in lines: [String], calendar: Calendar) -> DateInterval? {
        var periods = Set<DateInterval>()
        for line in lines {
            let found = dates(in: line, calendar: calendar)
            guard found.count == 2 else { continue }
            let between = (line as NSString).substring(
                with: NSRange(location: found[0].range.location + found[0].range.length,
                              length: found[1].range.location - found[0].range.location - found[0].range.length)
            )
            guard rangeConnectors.contains(normalized(between).trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            var rest = line as NSString
            for match in found.reversed() { rest = rest.replacingCharacters(in: match.range, with: " ") as NSString }
            guard lastAmount(in: rest as String) == nil else { continue }
            periods.insert(DateInterval(start: min(found[0].day, found[1].day), end: max(found[0].day, found[1].day)))
        }
        return periods.count == 1 ? periods.first : nil
    }

    /// Der eine Endstand ohne Datum; bei mehreren Beträgen keiner (#17).
    static func undatedClosingAmount(in lines: [String], currency: CurrencyCode, calendar: Calendar = .current) -> Money? {
        var amounts = Set<Money>()
        for line in lines {
            let text = normalized(line)
            guard !excluded.contains(where: text.contains),
                  closingKeywords.contains(where: text.contains),
                  dates(in: line, calendar: calendar).isEmpty,
                  let lineCurrency = statedCurrency(in: line, default: currency),
                  let amount = lastAmount(in: line) else { continue }
            amounts.insert(Money(amount: amount, currency: lineCurrency))
        }
        return amounts.count == 1 ? amounts.first : nil
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE")).uppercased()
    }

    private static func date(in line: String, calendar: Calendar) -> (Date, NSRange)? {
        // Das erste Datum der Zeile zählt.
        dates(in: line, calendar: calendar).first.map { ($0.day, $0.range) }
    }

    /// Alle gültigen Daten einer Zeile in Lesereihenfolge.
    private static func dates(in line: String, calendar: Calendar) -> [(day: Date, range: NSRange)] {
        let range = NSRange(line.startIndex..., in: line)
        var found: [(day: Int, month: Int, year: Int, range: NSRange)] = []
        for pattern in datePatterns {
            for match in pattern.regex.matches(in: line, range: range) {
                func value(_ group: Int) -> Int? {
                    Range(match.range(at: group), in: line).flatMap { Int(line[$0]) }
                }
                guard let day = value(pattern.order.day), let month = value(pattern.order.month),
                      let year = value(pattern.order.year) else { continue }
                found.append((day, month, year, match.range))
            }
        }
        for match in monthNameDate.matches(in: line, range: range) {
            guard let dayRange = Range(match.range(at: 1), in: line),
                  let nameRange = Range(match.range(at: 2), in: line),
                  let yearRange = Range(match.range(at: 3), in: line),
                  let day = Int(line[dayRange]), let year = Int(line[yearRange]) else { continue }
            // „März" wird zu „MARZ", „Maerz" bleibt „MAE".
            guard let month = monthNames[String(normalized(String(line[nameRange])).prefix(3))] else { continue }
            found.append((day, month, year, match.range))
        }
        var result: [(day: Date, range: NSRange)] = []
        for candidate in found.sorted(by: { $0.range.location < $1.range.location }) {
            let year = candidate.year < 100 ? candidate.year + 2000 : candidate.year
            var components = DateComponents()
            components.year = year
            components.month = candidate.month
            components.day = candidate.day
            guard let date = calendar.date(from: components),
                  calendar.component(.day, from: date) == candidate.day,
                  calendar.component(.month, from: date) == candidate.month else { continue }
            result.append((calendar.startOfDay(for: date), candidate.range))
        }
        return result
    }

    private static func lastAmount(in text: String) -> Decimal? {
        let range = NSRange(text.startIndex..., in: text)
        let matches = amountRegex.matches(in: text, range: range)
        // Mehrere Beträge in derselben Übersichtszeile können etwa einen
        // verfügbaren Rahmen oder einen Umrechnungswert enthalten.
        guard matches.count == 1, let match = matches.first,
              let span = Range(match.range, in: text) else { return nil }
        return CSVMoneyParser.parse(String(text[span]))
    }

    private static func statedCurrency(in text: String, default currency: CurrencyCode) -> CurrencyCode? {
        CSVMoneyParser.resolveCurrency(text, currencyRaw: nil, headerCurrency: nil, fallback: currency)
    }
}
