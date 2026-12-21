import Foundation

/// Tabellen mit Buchungstag, Wertstellung und einem bereits signierten Betrag.
/// Die Wertstellung kann neben dem Buchungstag oder unter ihm stehen.
enum BookingValueText {
    static func project(_ lines: [String], allowFlatTables: Bool = true) throws -> BalanceStatementText.Projection? {
        if allowFlatTables {
            if let result = try adjacentDates(lines) { return result }
            if let result = try runningBalances(lines) { return result }
        }
        guard let header = lines.indices.prefix(80).first(where: {
            let text = lines[$0].lowercased()
            return text.contains("buchungstag") || text.contains("booking date")
        }) else { return nil }
        let title = CSVDetection.comparisonKey(lines[header...].prefix(2).joined(separator: " "))
        guard title.contains("wertstellung") || title.contains("value date"),
              title.contains("buchungstext") || title.contains("description"),
              let marker = title.range(of: "betrag in ") ?? title.range(of: "amount in "),
              let code = title[marker.upperBound...].split(separator: " ").first,
              let currency = CSVMoneyParser.columnCurrency(String(code)) else { return nil }
        var rows = [["Date", "Description", "Amount", "Currency", "Value Date"]]
        var origins: [Int] = []
        var awaitingValueDate = false
        for index in lines.indices.dropFirst(header + 1) {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("kontostand am") || lower.hasPrefix("closing balance") { break }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let date = fields.first.map(String.init), let last = fields.last else { continue }
            let dated = date.wholeMatch(of: #/\d{1,2}\.\d{1,2}\.\d{4}|\d{4}-\d{2}-\d{2}/#) != nil
            let amount = last.wholeMatch(of: #/[+−-]?\d[\d.'’,]*[.,]\d{2}[+−-]?/#) != nil
            guard dated || amount else { continue }
            if dated, !amount, awaitingValueDate, CSVDateParser.parse(date) != nil {
                // Keine beschädigte zweite Buchung als Wertstellungszeile
                // verstecken. Ein unlesbarer Geldwert bleibt eine Fehlzeile.
                let suspicious = fields.dropFirst().contains { token in
                    token.first?.isLetter != true && token.contains(where: \.isNumber)
                        && (token.contains(",") || token.hasPrefix("-") || token.hasPrefix("+"))
                }
                if !suspicious {
                    let detail = fields.dropFirst().joined(separator: " ")
                    if !detail.isEmpty { rows[rows.count - 1][1] += " " + detail }
                    rows[rows.count - 1][4] = date
                    awaitingValueDate = false
                    continue
                }
            }
            // Fehlendes Datum und fehlender Betrag bleiben als eigene Zeile
            // für die gemeinsame Pflichtfeldprüfung erhalten.
            let body = fields.dropFirst(dated ? 1 : 0)
            let tail = amount ? amountSuffix(body) : (text: "", count: 0)
            let description = body.dropLast(tail.count).joined(separator: " ")
            rows.append([dated ? date : "", description, tail.text, currency.rawValue, ""])
            origins.append(index + 1)
            awaitingValueDate = dated && !tail.text.isEmpty
        }
        guard !origins.isEmpty else { return nil }
        return .init(rows: rows, firstLines: origins)
    }

    static func hasPairedDateHeading(_ line: String) -> Bool {
        guard line.utf8.count < 105 else { return false }
        switch CSVDetection.comparisonKey(line) {
        case "buchung wertstellung beschreibung betrag", "buchungstag wertstellung buchungstext betrag",
             "buchungsdatum wertstellung beschreibung betrag", "booking date value date description amount",
             "date value date description amount":
            return true
        default: return false
        }
    }

    /// Verrechnungskonten mit zwei Datumsfeldern und einem Betrag einschließlich
    /// Währung. Eine nachfolgende Stückzahl ist kein eigener Geldfluss.
    static func adjacentDates(_ lines: [String]) throws -> BalanceStatementText.Projection? {
        guard let header = lines.indices.prefix(80).first(where: {
            hasPairedDateHeading(lines[$0])
        }) else { return nil }
        var rows = [["Booking Date", "Value Date", "Description", "Amount", "Currency"]]
        var origins: [Int] = []
        var paired = false
        var section = lines[..<header].reversed().lazy.compactMap { StatementSection(title: $0) }.first
        var pending = IndexSet()
        for index in lines.indices.dropFirst(header + 1) {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if let heading = StatementSection(title: lines[index]) {
                section = heading
                continue
            }
            let fields = lines[index].split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            let firstIsDate = looksDated(first)
            let secondIsDate = fields.count > 1 && looksDated(fields[1])
            let currency = fields.last.flatMap { CSVMoneyParser.columnCurrency(String($0)) }
            let tail = amountSuffix(fields.dropLast())
            let signed = tail.text.first.map { "+-−".contains($0) } == true
            guard firstIsDate || (currency != nil && (signed || secondIsDate)) else {
                if fields.count > 2, ["stk.", "shares", "units"].contains(fields[1].lowercased()),
                   first.first?.isNumber == true, origins.last == index {
                    rows[rows.count - 1][2] += " " + fields.joined(separator: " ")
                }
                continue
            }
            if firstIsDate, secondIsDate, currency != nil { paired = true }
            let tailCount = tail.count + 1
            let complete = fields.count >= 3 + tailCount && firstIsDate && secondIsDate && currency != nil
            let amount = complete ? tail.text : ""
            let description = fields.dropFirst(2).dropLast(tailCount).joined(separator: " ")
            if section == .pending { pending.insert(rows.count) }
            rows.append([firstIsDate ? String(first) : "", secondIsDate ? String(fields[1]) : "",
                         description, amount, currency?.rawValue ?? ""])
            origins.append(index + 1)
        }
        if !pending.isEmpty {
            rows[0].append("Status")
            for index in rows.indices.dropFirst() {
                rows[index].append(pending.contains(index) ? "pending" : "booked")
            }
        }
        return paired ? .init(rows: rows, firstLines: origins) : nil
    }

    /// Einfache Textauszüge ohne Kopfzeile. Beide Salden und die explizite
    /// Auszugswährung begrenzen den Bereich, damit andere Tabellen mit
    /// mehreren Zahlen (etwa eine Wertpapierübersicht) nicht als Geld zählen.
    private static func runningBalances(_ lines: [String]) throws -> BalanceStatementText.Projection? {
        let currencies = Set(lines.prefix(60).compactMap { line -> CurrencyCode? in
            guard line.utf8.count <= 40 else { return nil }
            let parts = CSVDetection.comparisonKey(line).split(separator: " ")
            guard parts.count == 2, ["currency", "wahrung", "kontowahrung"].contains(parts[0]) else { return nil }
            return CSVMoneyParser.columnCurrency(String(parts[1]))
        })
        guard currencies.count == 1, let currency = currencies.first,
              let opening = lines.indices.prefix(80).first(where: {
                  let key = CSVDetection.comparisonKey(lines[$0])
                  return key.hasPrefix("opening balance ") || key.hasPrefix("anfangssaldo ")
              }),
              let closing = lines.indices.reversed().first(where: {
                  let key = CSVDetection.comparisonKey(lines[$0])
                  return key.hasPrefix("closing balance ") || key.hasPrefix("endsaldo ")
              }), closing > opening + 1 else { return nil }
        var rows = [["Date", "Description", "Amount", "Balance", "Currency"]]
        var origins: [Int] = []
        var hasPair = false
        for index in (opening + 1)..<closing {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let fields = lines[index].split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            let dated = looksDated(first)
            let balance = amountSuffix(fields[...])
            let amount = amountSuffix(fields.dropLast(balance.count))
            let consumed = balance.count + amount.count
            let pair = fields.count > consumed && [amount.text, balance.text].allSatisfy {
                $0.contains(where: \.isNumber) && CSVMoneyParser.parse($0) != nil
            }
            guard dated || pair else { continue }
            hasPair = hasPair || (dated && pair)
            rows.append([dated ? String(first) : "", fields.dropFirst().dropLast(consumed).joined(separator: " "),
                         pair ? amount.text : "", pair ? balance.text : "",
                         currency.rawValue])
            origins.append(index + 1)
        }
        return hasPair ? .init(rows: rows, firstLines: origins) : nil
    }

    /// Bei PDF-Text können Vorzeichen und Tausendergruppen eigene Wörter
    /// sein. Eine Zahl im Buchungstext (z. B. „Filiale 12“) darf nicht ohne
    /// eindeutige Grenze zum Geldbetrag werden.
    private static func amountSuffix(_ fields: ArraySlice<Substring>) -> (text: String, count: Int) {
        guard let last = fields.last else { return ("", 0) }
        var start = fields.endIndex - 1
        if last.wholeMatch(of: #/\d{3}[.,]\d{2}/#) != nil {
            while start > fields.startIndex {
                let part = fields[start - 1]
                guard part.wholeMatch(of: #/[+−–-]?\d{1,3}/#) != nil else { break }
                start -= 1
                if part.count != 3 || part.first?.isNumber != true { break }
            }
        }
        let count = fields.endIndex - start
        let raw = fields[start...].joined(separator: " ")
        if start > fields.startIndex, let sign = BalanceStatementText.detachedSign(fields[start - 1]) {
            return (sign + raw, count + 1)
        }
        if count > 1, raw.first?.isNumber == true { return ("", count) }
        return (raw, count)
    }

    private static func looksDated(_ raw: Substring) -> Bool {
        raw.wholeMatch(of: #/\d{1,2}[.\/-]\d{1,2}[.\/-]\d{2,4}|\d{4}-\d{2}-\d{2}/#) != nil
    }
}
