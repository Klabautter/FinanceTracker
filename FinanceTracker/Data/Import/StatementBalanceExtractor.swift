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
///
/// `monthFirst` ist die Reihenfolge der Datei, wie die Buchungszeilen sie
/// ergeben. Verraten sie keine, gilt die der übrigen Daten im Text; bleibt
/// ein Datum mehrdeutig, gibt es dazu keinen Stand.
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
        (try! NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})-(\d{2})\b"#), (3, 2, 1))
    ]
    /// „09/30/2026" oder „30/09/2026": Die Reihenfolge gibt die Datei vor.
    private static let slashDate = try! NSRegularExpression(pattern: #"\b(\d{1,2})/(\d{1,2})/(\d{4})\b"#)
    /// „31 Oct 2026", „1. September 2026", „30 Sept. 2026".
    private static let monthNameDate = try! NSRegularExpression(
        pattern: #"\b(\d{1,2})\.?\s+([A-Za-zÄäÖöÜü]{3,9})\.?\s+(\d{4})\b"#
    )
    /// Betrag mit zwei Nachkommastellen, optional mit Tausendertrennern
    /// und Vorzeichen davor oder dahinter („2.415,65-", „1.234,56 S").
    private static let amountRegex = try! NSRegularExpression(
        pattern: #"(?<![\d.,'’])(?:\(\s*)?[+−-]?\s?[€$£]?\s?[+−-]?(?:\d{1,3}(?:[.,'’\p{Zs}]\d{3})+|\d+)[.,]\d{2}(?![\d.,'’])(?:\s?[+−-])?(?:\s?\))?(?:\s?(?:[A-Z]{3}|[€$£])?\s?(?:SOLL|HABEN|Soll|Haben|DR|CR|[SHDC])(?![\p{L}\d]))?"#
    )

    private static let openingKeywords = [
        "ANFANGSSALDO", "ANFANGSBESTAND", "ALTER SALDO", "ALTER KONTOSTAND",
        "OPENING BALANCE", "STARTING BALANCE", "BEGINNING BALANCE", "BALANCE BROUGHT FORWARD", "PREVIOUS BALANCE"
    ]

    private static func isOpening(_ text: String) -> Bool {
        openingKeywords.contains(where: text.contains) ||
            (text.contains("KONTOSTAND AM") && text.contains("AUSZUG NR"))
    }

    static func openingBalance(in lines: [String], currency: CurrencyCode, monthFirst: Bool? = nil) -> Money? {
        let monthFirst = monthFirst ?? CSVDateParser.order(inText: lines).isMonthFirst
        var amounts = Set<Money>()
        var dated: [Date: Set<Money>] = [:]
        for line in lines {
            let text = normalized(line)
            // Einige Abrechnungen bezeichnen beide Stände nur mit
            // „Kontostand am“. Nur das Paar an den beiden ausgewiesenen
            // Periodengrenzen belegt, welcher Betrag der Anfangsstand ist.
            if text.trimmingCharacters(in: .whitespaces).hasPrefix("KONTOSTAND AM "),
               !excluded.contains(where: text.contains),
               let match = dates(in: line, calendar: .current, monthFirst: monthFirst).first, let day = match.day {
                let rest = (line as NSString).replacingCharacters(in: match.range, with: " ")
                if let code = statedCurrency(in: rest, default: currency), let value = lastAmount(in: rest) {
                    dated[day, default: []].insert(Money(amount: value, currency: code))
                }
            }
            guard isOpening(text), !closingKeywords.contains(where: text.contains),
                  !excluded.contains(where: text.contains) else { continue }
            var rest = line as NSString
            for match in dates(in: line, calendar: .current, monthFirst: monthFirst).reversed() {
                rest = rest.replacingCharacters(in: match.range, with: " ") as NSString
            }
            guard let code = statedCurrency(in: rest as String, default: currency),
                  let value = lastAmount(in: rest as String) else { continue }
            amounts.insert(Money(amount: value, currency: code))
        }
        if dated.count == 2, let period = statementPeriod(in: lines, calendar: .current, monthFirst: monthFirst),
           let first = dated[period.start], let last = dated[period.end],
           last.count == 1, first.first?.currency == last.first?.currency {
            amounts.formUnion(first)
        }
        return amounts.count == 1 ? amounts.first : nil
    }

    static func closingBalance(
        in lines: [String],
        currency: CurrencyCode,
        monthFirst: Bool? = nil,
        calendar: Calendar = .current
    ) -> ReportedBalance? {
        let monthFirst = monthFirst ?? CSVDateParser.order(inText: lines).isMonthFirst
        var candidates: [(day: Date, amount: Money)] = []
        for line in lines {
            guard !excluded.contains(where: normalized(line).contains),
                  // Das erste Datum der Zeile zählt.
                  let match = dates(in: line, calendar: calendar, monthFirst: monthFirst).first,
                  let day = match.day else { continue }
            // Das Stichwort steht vor dem Datum („Kontostand am …"); eine
            // Buchungszeile beginnt mit dem Datum und zählt nicht.
            let beforeDate = normalized((line as NSString).substring(to: match.range.location))
            guard !isOpening(normalized(line)), keywords.contains(where: beforeDate.contains) else { continue }
            let rest = (line as NSString).replacingCharacters(in: match.range, with: " ")
            guard let lineCurrency = statedCurrency(in: rest, default: currency),
                  let amount = lastAmount(in: rest) else { continue }
            candidates.append((day, Money(amount: amount, currency: lineCurrency)))
        }
        if candidates.isEmpty,
           let periodEnd = statementPeriod(in: lines, calendar: calendar, monthFirst: monthFirst)?.end,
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
    private static func statementPeriod(in lines: [String], calendar: Calendar, monthFirst: Bool?) -> DateInterval? {
        var periods = Set<DateInterval>()
        for line in lines {
            let found = dates(in: line, calendar: calendar, monthFirst: monthFirst)
            guard found.count == 2, let first = found[0].day, let second = found[1].day else { continue }
            let between = (line as NSString).substring(
                with: NSRange(location: found[0].range.location + found[0].range.length,
                              length: found[1].range.location - found[0].range.location - found[0].range.length)
            )
            guard rangeConnectors.contains(normalized(between).trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            var rest = line as NSString
            for match in found.reversed() { rest = rest.replacingCharacters(in: match.range, with: " ") as NSString }
            guard lastAmount(in: rest as String) == nil else { continue }
            periods.insert(DateInterval(start: min(first, second), end: max(first, second)))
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
                  dates(in: line, calendar: calendar, monthFirst: nil).isEmpty,
                  let lineCurrency = statedCurrency(in: line, default: currency),
                  let amount = lastAmount(in: line) else { continue }
            amounts.insert(Money(amount: amount, currency: lineCurrency))
        }
        return amounts.count == 1 ? amounts.first : nil
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE")).uppercased()
    }

    /// Ein Datum in einer Zeile. `day` fehlt, wenn ein Datum mit
    /// Schrägstrichen dasteht, sein Tag aber nicht feststeht („04/03/2026"
    /// ohne Reihenfolge der Datei).
    private struct FoundDate {
        let day: Date?
        let range: NSRange
    }

    /// Alle Daten einer Zeile in Lesereihenfolge.
    private static func dates(in line: String, calendar: Calendar, monthFirst: Bool?) -> [FoundDate] {
        let range = NSRange(line.startIndex..., in: line)
        func text(_ match: NSTextCheckingResult, _ group: Int) -> String {
            (line as NSString).substring(with: match.range(at: group))
        }
        func number(_ match: NSTextCheckingResult, _ group: Int) -> Int? { Int(text(match, group)) }
        var found: [FoundDate] = []
        for pattern in datePatterns {
            for match in pattern.regex.matches(in: line, range: range) {
                if let day = startOfDay(number(match, pattern.order.day), number(match, pattern.order.month),
                                        number(match, pattern.order.year), calendar) {
                    found.append(FoundDate(day: day, range: match.range))
                }
            }
        }
        for match in slashDate.matches(in: line, range: range) {
            let year = number(match, 3)
            let readings = (monthFirst.map { [$0] } ?? [false, true]).compactMap { monthFirst in
                startOfDay(number(match, monthFirst ? 2 : 1), number(match, monthFirst ? 1 : 2), year, calendar)
            }
            found.append(FoundDate(day: Set(readings).count == 1 ? readings[0] : nil, range: match.range))
        }
        for match in monthNameDate.matches(in: line, range: range) {
            if let day = startOfDay(number(match, 1), CSVDateParser.month(named: text(match, 2)), number(match, 3), calendar) {
                found.append(FoundDate(day: day, range: match.range))
            }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    private static func startOfDay(_ day: Int?, _ month: Int?, _ year: Int?, _ calendar: Calendar) -> Date? {
        guard let day, let month, let year else { return nil }
        let components = DateComponents(year: year < 100 ? year + 2000 : year, month: month, day: day)
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day,
              calendar.component(.month, from: date) == month else { return nil }
        return calendar.startOfDay(for: date)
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
