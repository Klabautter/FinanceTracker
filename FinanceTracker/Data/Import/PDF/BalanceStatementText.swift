import Foundation

/// Fallback für PDF-Kontoauszüge, deren Textextraktion die Spaltenpositionen
/// verloren hat: Getrennte Spalten für Eingang und Ausgang („DATUM TYP
/// BESCHREIBUNG ZAHLUNGSEINGANG ZAHLUNGSAUSGANG SALDO", englisch „DATE TYPE
/// DESCRIPTION MONEY IN MONEY OUT BALANCE") erscheinen im Text als ein
/// vorzeichenloser Betrag vor dem Saldo. Die Richtung wird nie geraten,
/// sondern allein aus dem laufenden Saldo abgeleitet und gegen die
/// Kontoübersicht (Anfangssaldo, Summe Eingänge, Summe Ausgänge, Endsaldo)
/// geprüft. Mehrzeilige Daten und Beschreibungen, wiederholte Überschriften
/// und Seitenfüße werden strukturell erkannt, ohne Bank- oder Kundennamen.
///
/// - Returns: `[Kopfzeile, Datenzeilen…]` mit den Spalten Date, Type (nur wenn
///   der Auszug eine Art-Spalte hat), Description, Amount (mit Vorzeichen),
///   Currency und Balance; `nil`, wenn der Text nicht dieses Format hat.
/// - Throws: `ImportError.unsupportedFormat`, wenn das Format erkannt ist,
///   der Auszug aber unvollständig oder mehrdeutig ist. Keine Zeile wird still
///   verworfen.
enum BalanceStatementText {
    struct Projection {
        let rows: [[String]]
        /// Einsbasierte Textzeilen für die Rückverfolgung auf die PDF-Seite.
        let firstLines: [Int]
    }

    static func rows(from text: String) throws -> [[String]]? {
        try project(text.components(separatedBy: .newlines))?.rows
    }

    static func hasSummary(in lines: [String]) -> Bool {
        lines.prefix(80).contains { Header.kind(of: $0) == .summary }
    }

    static func hasTypedHeader(_ line: String) -> Bool {
        Header.kind(of: line) == .transactions && Header.has(Header.type, in: line)
    }

    static func isCompleteDateCell(_ tokens: [String]) -> Bool {
        guard tokens.count == 3, let date = dateStart(tokens.joined(separator: " ")) else { return false }
        return date.tokenCount == tokens.count && date.year != nil
    }

    static func hasAmountAndBalance(_ line: String) -> Bool {
        pair(in: line) != nil
    }

    static func project(_ rawLines: [String]) throws -> Projection? {
        let lines = rawLines.map(normalized)
        guard let headerIndex = lines.firstIndex(where: { Header.kind(of: $0) == .transactions }) else {
            return nil
        }
        let hasType = Header.has(Header.type, in: lines[headerIndex])
        let records = try collectRecords(lines, from: headerIndex + 1)
        let summaries = summaryRows(lines)
        var columns = ["Date"]
        if hasType { columns.append("Type") }
        columns += ["Description", "Amount", "Currency", "Balance"]

        if records.isEmpty {
            guard !summaries.isEmpty else { return nil }
            let separator = CSVMoneyParser.decimalSeparator(in: summaries.flatMap { $0.values.map(\.number) })
            let parsedSummaries = try summaries.map { try Summary($0, separator: separator) }
            if parsedSummaries.allSatisfy({ $0.incoming == 0 && $0.outgoing == 0 && $0.opening == $0.ending }) {
                return Projection(rows: [columns], firstLines: [])
            }
            throw failure(String(localized: "Der Auszug nennt eine Kontoübersicht, enthält aber keine lesbaren Transaktionen."))
        }
        guard !summaries.isEmpty else {
            throw failure(String(localized: "Der Auszug nennt keinen Anfangs- und Endsaldo. Ohne ihn lässt sich nicht sicher bestimmen, ob eine Transaktion Eingang oder Ausgang ist."))
        }

        var parsed = try records.map { try parse($0, hasType: hasType) }
        // Zweizeilige Art-Zelle („SEPA" / „Echtzeitüberweisung") um eine
        // einzeilige Beschreibung: nur, wenn das erste Wort der Betragszeile
        // sonst nirgends im Auszug als Art vorkommt.
        let vocabulary = Set(parsed.filter { $0.alternative == nil }.map(\.type))
        for index in parsed.indices {
            if let alternative = parsed[index].alternative, !vocabulary.contains(parsed[index].type) {
                parsed[index].type = alternative.type
                parsed[index].description = alternative.description
            }
        }
        let samples = parsed.flatMap { [$0.amount.number, $0.balance.number] }
            + summaries.flatMap { $0.values.map(\.number) }
        let separator = CSVMoneyParser.decimalSeparator(in: samples)
        if separator == nil, samples.contains(where: CSVMoneyParser.isAmbiguous) {
            throw failure(String(localized: "Das Dezimaltrennzeichen der Beträge im Auszug ist nicht eindeutig."))
        }
        let entries = try parsed.map { try Entry($0, separator: separator) }
        let currency = entries[0].currency
        guard entries.allSatisfy({ $0.currency == currency }) else { throw mixedCurrencies }

        var results: [[Decimal]] = []
        for raw in summaries {
            let summary = try Summary(raw, separator: separator)
            guard summary.currency == currency else { throw mixedCurrencies }
            for reversed in [false, true] {
                if let signed = summary.verify(entries, reversed: reversed), !results.contains(signed) {
                    results.append(signed)
                }
            }
        }
        guard results.count == 1, let signed = results.first else {
            if results.isEmpty {
                throw failure(String(localized: "Die Transaktionen ergeben mit dem laufenden Saldo nicht die Kontoübersicht (Anfangssaldo, Ein- und Ausgänge, Endsaldo). Möglicherweise fehlen Zeilen."))
            }
            throw failure(String(localized: "Mehrere Kontoübersichten passen zum laufenden Saldo. Die Richtung der Transaktionen ist unklar."))
        }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.timeZone = TimeZone(identifier: "UTC")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let body = zip(entries, signed).map { entry, amount -> [String] in
            var row = [dateFormatter.string(from: entry.date)]
            if hasType { row.append(entry.type) }
            row += [entry.description, plain(amount), currency.rawValue, plain(entry.balance)]
            return row
        }
        return Projection(rows: [columns] + body, firstLines: records.map(\.firstLine))
    }

    // MARK: - Überschriften

    private enum Header {
        enum Kind { case transactions, summary }

        static let date = ["DATUM", "DATE", "BUCHUNGSDATUM", "BUCHUNGSTAG", "BOOKING DATE"]
        static let type = ["TYP", "TYPE", "ART", "BUCHUNGSART"]
        static let incoming = ["ZAHLUNGSEINGANG", "ZAHLUNGSEINGANGE", "EINGANG", "EINGANGE", "GUTSCHRIFT",
                               "GUTSCHRIFTEN", "HABEN", "EINZAHLUNGEN", "MONEY IN", "PAID IN", "CREDIT",
                               "CREDITS", "DEPOSITS"]
        static let outgoing = ["ZAHLUNGSAUSGANG", "ZAHLUNGSAUSGANGE", "AUSGANG", "AUSGANGE", "BELASTUNG",
                               "BELASTUNGEN", "LASTSCHRIFT", "SOLL", "AUSZAHLUNGEN", "MONEY OUT", "PAID OUT",
                               "DEBIT", "DEBITS", "WITHDRAWALS"]
        static let balance = ["SALDO", "KONTOSTAND", "BALANCE"]
        static let opening = ["ANFANGSSALDO", "ALTER SALDO", "ALTER KONTOSTAND", "OPENING BALANCE",
                              "STARTING BALANCE", "BEGINNING BALANCE", "START BALANCE"]
        static let ending = ["ENDSALDO", "NEUER SALDO", "NEUER KONTOSTAND", "ENDING BALANCE",
                             "CLOSING BALANCE", "END BALANCE"]

        static func words(_ line: String) -> [String] {
            line.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .uppercased()
                .split(whereSeparator: { !$0.isLetter })
                .map(String.init)
        }

        /// Position des ersten passenden Begriffs (in Wörtern), sonst `nil`.
        static func position(of phrases: [String], in words: [String]) -> Int? {
            var best: Int?
            for phrase in phrases {
                let parts = phrase.split(separator: " ").map(String.init)
                guard parts.count <= words.count else { continue }
                for start in 0...(words.count - parts.count)
                where Array(words[start..<start + parts.count]) == parts {
                    best = min(best ?? start, start)
                    break
                }
            }
            return best
        }

        static func has(_ phrases: [String], in line: String) -> Bool {
            position(of: phrases, in: words(line)) != nil
        }

        static func kind(of line: String) -> Kind? {
            guard line.count < 160, !line.contains(where: \.isNumber) else { return nil }
            let words = words(line)
            let found = { (phrases: [String]) in position(of: phrases, in: words) != nil }
            guard found(incoming), found(outgoing) else { return nil }
            if found(opening), found(ending) { return .summary }
            if found(date), found(balance), !found(opening), !found(ending) { return .transactions }
            return nil
        }

        /// Reihenfolge der vier Übersichtsspalten (opening, in, out, ending).
        static func summaryOrder(_ line: String) -> [Int]? {
            let words = words(line)
            guard let a = position(of: opening, in: words), let b = position(of: incoming, in: words),
                  let c = position(of: outgoing, in: words), let d = position(of: ending, in: words),
                  Set([a, b, c, d]).count == 4 else { return nil }
            let sorted = [a, b, c, d].sorted()
            return [a, b, c, d].compactMap { sorted.firstIndex(of: $0) }
        }
    }

    /// Abschnittsüberschrift in Großbuchstaben („HAFTUNGSAUSSCHLUSS",
    /// „DISCLAIMER"): Danach folgen keine Buchungen mehr bis zur nächsten
    /// Tabellenüberschrift.
    private static func isHeading(_ line: String) -> Bool {
        let letters = line.filter(\.isLetter)
        return letters.count >= 5 && !line.contains(where: \.isNumber) && letters.allSatisfy { !$0.isLowercase }
    }

    // MARK: - Geldbeträge

    private struct RawMoney: Hashable {
        let number: String
        let currency: CurrencyCode
    }

    private static func isNumber(_ token: Substring) -> Bool {
        var body = token
        if let first = body.first, "-+\u{2212}".contains(first) { body = body.dropFirst() }
        guard let first = body.first, let last = body.last, first.isASCII, first.isNumber,
              last.isASCII, last.isNumber else { return false }
        return body.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == "." || $0 == "," || $0 == "'" }
    }

    private static func currency(_ token: Substring) -> CurrencyCode? {
        if token.count == 3, token.allSatisfy({ $0.isUppercase && $0.isASCII }) {
            return CSVMoneyParser.columnCurrency(String(token))
        }
        guard token.count == 1, let char = token.first, !char.isLetter, !char.isNumber else { return nil }
        return CSVMoneyParser.columnCurrency(String(token))
    }

    /// Ein Token mit angehängtem Währungszeichen: „€100.00", „-€5.00", „12,30€".
    private static func glued(_ token: Substring) -> RawMoney? {
        var body = token
        var sign = ""
        if let first = body.first, "-+\u{2212}".contains(first) {
            sign = String(first)
            body = body.dropFirst()
        }
        if let code = currency(body.prefix(1)) {
            var rest = body.dropFirst()
            if sign.isEmpty, let first = rest.first, "-+\u{2212}".contains(first) {
                sign = String(first)
                rest = rest.dropFirst()
            }
            return isNumber(rest) && rest.first?.isNumber == true ? RawMoney(number: sign + rest, currency: code) : nil
        }
        if let code = currency(body.suffix(1)), isNumber(body.dropLast()), body.first?.isNumber == true {
            return RawMoney(number: sign + body.dropLast(), currency: code)
        }
        return nil
    }

    /// Bis zu `limit` Geldbeträge am Zeilenende, von links nach rechts.
    private static func trailingMoney(_ line: String, limit: Int) -> (prefix: [Substring], values: [RawMoney]) {
        var tokens = line.split(separator: " ")
        var values: [RawMoney] = []
        while values.count < limit, let last = tokens.last {
            var value: RawMoney
            if let code = currency(last), tokens.count >= 2, isNumber(tokens[tokens.count - 2]) {
                value = RawMoney(number: String(tokens[tokens.count - 2]), currency: code)
                tokens.removeLast(2)
            } else if isNumber(last), tokens.count >= 2, let code = currency(tokens[tokens.count - 2]) {
                value = RawMoney(number: String(last), currency: code)
                tokens.removeLast(2)
            } else if isNumber(last), tokens.count >= 3, let code = currency(tokens[tokens.count - 3]),
                      let sign = detachedSign(tokens[tokens.count - 2]) {
                value = RawMoney(number: sign + String(last), currency: code)
                tokens.removeLast(3)
            } else if let money = glued(last) {
                value = money
                tokens.removeLast()
            } else {
                break
            }
            // Ein abgesetztes Vorzeichen muss der Saldenprüfung genauso
            // unterliegen wie eines, das direkt an der Zahl steht.
            if let marker = tokens.last, let sign = detachedSign(marker) {
                value = RawMoney(number: sign + value.number, currency: value.currency)
                tokens.removeLast()
            }
            values.insert(value, at: 0)
        }
        return (tokens, values)
    }

    static func detachedSign(_ token: Substring) -> String? {
        switch token {
        case "−", "–", "-": "-"
        case "+": "+"
        default: nil
        }
    }

    private static func pair(in line: String) -> (prefix: [Substring], amount: RawMoney, balance: RawMoney)? {
        let found = trailingMoney(line, limit: 2)
        guard found.values.count == 2 else { return nil }
        return (found.prefix, found.values[0], found.values[1])
    }

    // MARK: - Kontoübersicht

    private struct RawSummary {
        /// opening, in, out, ending
        let values: [RawMoney]
    }

    private static func summaryRows(_ lines: [String]) -> [RawSummary] {
        var result: [RawSummary] = []
        for (index, line) in lines.enumerated() where Header.kind(of: line) == .summary {
            guard let order = Header.summaryOrder(line) else { continue }
            for next in lines[(index + 1)...] where !next.isEmpty {
                let found = trailingMoney(next, limit: 4)
                guard found.values.count == 4 else { break }
                result.append(RawSummary(values: order.map { found.values[$0] }))
            }
        }
        return result
    }

    private struct Summary {
        let opening: Decimal
        let incoming: Decimal
        let outgoing: Decimal
        let ending: Decimal
        let currency: CurrencyCode

        init(_ raw: RawSummary, separator: Character?) throws {
            let values = try raw.values.map { try BalanceStatementText.decimal($0.number, separator: separator) }
            let codes = Set(raw.values.map(\.currency))
            guard codes.count == 1, let code = codes.first else { throw BalanceStatementText.mixedCurrencies }
            opening = values[0]
            incoming = values[1]
            outgoing = values[2]
            ending = values[3]
            currency = code
        }

        /// Vorzeichenbehaftete Beträge in Dokumentreihenfolge, wenn jede Buchung
        /// genau eine Richtung zum laufenden Saldo hat und alle Summen stimmen.
        func verify(_ entries: [Entry], reversed: Bool) -> [Decimal]? {
            guard incoming >= 0, outgoing >= 0, opening + incoming - outgoing == ending else { return nil }
            var signed = Array(repeating: Decimal(0), count: entries.count)
            var previous = opening
            var sumIn = Decimal(0)
            var sumOut = Decimal(0)
            let order = reversed ? Array(entries.indices.reversed()) : Array(entries.indices)
            for index in order {
                let entry = entries[index]
                let amount: Decimal
                if entry.magnitude == 0, entry.balance == previous {
                    amount = 0
                } else if previous + entry.magnitude == entry.balance, entry.explicitSign != .minus {
                    amount = entry.magnitude
                    sumIn += amount
                } else if previous - entry.magnitude == entry.balance, entry.explicitSign != .plus {
                    amount = -entry.magnitude
                    sumOut += entry.magnitude
                } else {
                    return nil
                }
                signed[index] = amount
                previous = entry.balance
            }
            guard previous == ending, sumIn == incoming, sumOut == outgoing else { return nil }
            return signed
        }
    }

    // MARK: - Buchungen

    private struct RawRecord {
        var lines: [String]
        var firstLine: Int
        var moneyIndex: Int?
        var pairCount = 0
        var takesTrailingYear: Bool
    }

    private static func collectRecords(_ lines: [String], from start: Int) throws -> [RawRecord] {
        var records: [RawRecord] = []
        var current: RawRecord?
        var inTable = true

        func finish() throws {
            guard let record = current else { return }
            current = nil
            guard record.moneyIndex != nil, record.pairCount == 1 else { throw missingAmount(record.firstLine) }
            records.append(record)
        }

        for index in start..<lines.count {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let line = lines[index]
            guard !line.isEmpty else { continue }
            if Header.kind(of: line) == .transactions {
                inTable = true
                continue
            }
            if inTable, let date = dateStart(line) {
                try finish()
                var record = RawRecord(lines: [line], firstLine: index + 1, takesTrailingYear: date.year == nil)
                if pair(in: line) != nil {
                    record.moneyIndex = 0
                    record.pairCount = 1
                }
                current = record
                continue
            }
            guard var record = current else {
                if isHeading(line) { inTable = false }
                continue
            }
            if record.moneyIndex == nil {
                record.lines.append(line)
                if leadingYear(line) != nil { record.takesTrailingYear = false }
                if pair(in: line) != nil {
                    record.moneyIndex = record.lines.count - 1
                    record.pairCount += 1
                }
                current = record
            } else if record.takesTrailingYear, leadingYear(line) != nil {
                // Zweite Zeile der Datumszelle unter der Betragszeile („2024 …").
                record.lines.append(line)
                record.takesTrailingYear = false
                if pair(in: line) != nil { record.pairCount += 1 }
                current = record
                try finish()
            } else {
                // Alles nach der Betragszeile, das kein neues Datum ist, gehört
                // nicht zur Buchung (Seitenfuß, Hinweise). Beträge darin fallen
                // über den laufenden Saldo auf.
                try finish()
                if isHeading(line) { inTable = false }
            }
        }
        try finish()
        return records
    }

    private struct DateStart {
        let tokenCount: Int
        let day: Int?
        let month: String?
        let numeric: String?
        let year: Int?
    }

    /// „01 Apr.", „01 Apr. 2024", „1. Juli 2024", „20 Sep 2024", „01.04.2024".
    private static func dateStart(_ line: String) -> DateStart? {
        let tokens = line.split(separator: " ")
        guard let first = tokens.first else { return nil }
        if first.contains("."), first.filter({ $0 == "." }).count == 2,
           first.split(separator: ".").last.map({ [2, 4].contains($0.count) }) == true,
           let date = CSVDateParser.parse(String(first)) {
            let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC") ?? .gmt, from: date).year
            return DateStart(tokenCount: 1, day: nil, month: nil, numeric: String(first), year: year)
        }
        let dayText = first.hasSuffix(".") ? first.dropLast() : first
        guard tokens.count >= 2, (1...2).contains(dayText.count), dayText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let day = Int(dayText), (1...31).contains(day) else { return nil }
        let monthToken = tokens[1].hasSuffix(".") ? tokens[1].dropLast() : tokens[1]
        guard monthToken.count >= 3, monthToken.allSatisfy(\.isLetter),
              CSVDateParser.parse("1 \(monthToken) 2000") != nil else { return nil }
        if tokens.count >= 3, let year = year(tokens[2]) {
            return DateStart(tokenCount: 3, day: day, month: String(monthToken), numeric: nil, year: year)
        }
        return DateStart(tokenCount: 2, day: day, month: String(monthToken), numeric: nil, year: nil)
    }

    private static func year(_ token: Substring) -> Int? {
        guard token.count == 4, token.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(token), (1990...2100).contains(value) else { return nil }
        return value
    }

    private static func leadingYear(_ line: String) -> Int? {
        line.split(separator: " ").first.flatMap(year)
    }

    private struct ParsedRecord {
        let date: Date
        var type: String
        var description: String
        let alternative: (type: String, description: String)?
        let amount: RawMoney
        let balance: RawMoney
    }

    private static func parse(_ record: RawRecord, hasType: Bool) throws -> ParsedRecord {
        guard let moneyIndex = record.moneyIndex, let start = dateStart(record.lines[0]) else {
            throw missingAmount(record.firstLine)
        }
        var segments: [[Substring]] = record.lines.map { $0.split(separator: " ") }
        var amount: RawMoney?
        var balance: RawMoney?
        if let found = pair(in: record.lines[moneyIndex]) {
            segments[moneyIndex] = found.prefix
            amount = found.amount
            balance = found.balance
        }
        guard let amount, let balance else { throw missingAmount(record.firstLine) }
        segments[0].removeFirst(min(start.tokenCount, segments[0].count))

        // Jahr: in der Datumszeile, am Anfang einer Folgezeile (zweite Zeile
        // der Datumszelle) oder genau ein Jahreswert mitten im Text.
        var year = start.year
        var yearLine: Int? = start.year == nil ? nil : 0
        if year == nil {
            for index in segments.indices.dropFirst() {
                if let first = segments[index].first, let value = BalanceStatementText.year(first) {
                    year = value
                    yearLine = index
                    segments[index].removeFirst()
                    break
                }
            }
        }
        if year == nil {
            let standalone = segments.flatMap { $0.compactMap(BalanceStatementText.year) }
            if Set(standalone).count > 1 { throw ambiguousYear(record.firstLine) }
            if let value = standalone.first {
                year = value
                removeFirst(in: &segments) { BalanceStatementText.year($0) == value ? [] : nil }
            }
        }
        if year == nil {
            let suffixes = segments.flatMap { $0.compactMap(gluedYear) }
            if Set(suffixes.map(\.year)).count > 1 { throw ambiguousYear(record.firstLine) }
            if let value = suffixes.first?.year {
                year = value
                removeFirst(in: &segments) { token in
                    gluedYear(token).flatMap { $0.year == value ? [$0.rest] : nil }
                }
            }
        }
        guard let year else { throw ambiguousYear(record.firstLine) }

        let dateText: String
        if let numeric = start.numeric {
            dateText = numeric
        } else if let day = start.day, let month = start.month {
            dateText = "\(day) \(month) \(year)"
        } else {
            throw invalidDate(record.firstLine)
        }
        guard let date = CSVDateParser.parse(dateText) else { throw invalidDate(record.firstLine) }

        var type = ""
        var alternative: (type: String, description: String)?
        if hasType, let yearLine, yearLine > moneyIndex, moneyIndex > 0, segments[moneyIndex].count >= 2,
           segments[0].count == 1, isTypeWord(segments[0][0]),
           segments[yearLine].count == 1, isTypeWord(segments[yearLine][0]) {
            let rest = segments.indices.filter { $0 != 0 && $0 != yearLine }.flatMap { segments[$0] }
            alternative = ("\(segments[0][0]) \(segments[yearLine][0])", rest.joined(separator: " "))
        }
        if hasType {
            // Die Art-Zelle steht direkt hinter der Datumszelle; liegt das Jahr
            // unter der Betragszeile, steht sie allein vor dem Betrag.
            let from: Int
            switch yearLine {
            case let line? where line > moneyIndex: from = moneyIndex
            case let line?: from = line
            case nil: from = 0
            }
            if let index = segments[from...].firstIndex(where: { !$0.isEmpty }),
               let token = segments[index].first, isTypeWord(token) {
                type = String(token)
                segments[index].removeFirst()
            }
        }
        let description = segments.flatMap { $0 }.joined(separator: " ")
        return ParsedRecord(date: date, type: type, description: description, alternative: alternative,
                            amount: amount, balance: balance)
    }

    private static func isTypeWord(_ token: Substring) -> Bool {
        guard token.count >= 2, let first = token.first, first.isUppercase else { return false }
        return token.allSatisfy { $0.isLetter || $0 == "-" }
    }

    /// „SECT.2024" → ("SECT.", 2024): Das Jahr der Datumszelle klebt am Text.
    private static func gluedYear(_ token: Substring) -> (rest: Substring, year: Int)? {
        guard token.count > 4, let value = year(token.suffix(4)),
              let before = token.dropLast(4).last, !before.isNumber else { return nil }
        return (token.dropLast(4), value)
    }

    /// Ersetzt das erste Token, für das `replacement` nicht `nil` liefert.
    private static func removeFirst(in segments: inout [[Substring]], replacement: (Substring) -> [Substring]?) {
        for line in segments.indices {
            for index in segments[line].indices {
                if let new = replacement(segments[line][index]) {
                    segments[line].replaceSubrange(index...index, with: new.filter { !$0.isEmpty })
                    return
                }
            }
        }
    }

    private enum ExplicitSign { case none, plus, minus }

    private struct Entry {
        let date: Date
        let type: String
        let description: String
        let magnitude: Decimal
        let explicitSign: ExplicitSign
        let balance: Decimal
        let currency: CurrencyCode

        init(_ record: ParsedRecord, separator: Character?) throws {
            guard record.amount.currency == record.balance.currency else {
                throw BalanceStatementText.mixedCurrencies
            }
            let value = try BalanceStatementText.decimal(record.amount.number, separator: separator)
            let first = record.amount.number.first
            explicitSign = first == "+" ? .plus : (first == "-" || first == "\u{2212}") ? .minus : .none
            magnitude = value < 0 ? -value : value
            balance = try BalanceStatementText.decimal(record.balance.number, separator: separator)
            currency = record.amount.currency
            date = record.date
            type = record.type
            description = record.description
        }
    }

    // MARK: - Hilfen

    private static func decimal(_ raw: String, separator: Character?) throws -> Decimal {
        guard let value = CSVMoneyParser.parse(raw.replacingOccurrences(of: "\u{2212}", with: "-"),
                                               decimalSeparator: separator) else {
            throw failure(String(localized: "Ein Betrag oder Saldo im Auszug ist nicht lesbar."))
        }
        return value
    }

    private static func normalized(_ line: String) -> String {
        line.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    /// Dezimalpunkt, mindestens zwei Nachkommastellen: „-97.00", „50152.41".
    private static func plain(_ value: Decimal) -> String {
        var text = "\(value)"
        if let dot = text.firstIndex(of: ".") {
            let decimals = text.distance(from: dot, to: text.endIndex) - 1
            if decimals < 2 { text += String(repeating: "0", count: 2 - decimals) }
        } else {
            text += ".00"
        }
        return text
    }

    private static func failure(_ reason: String) -> ImportError {
        .unsupportedFormat(reason: reason)
    }

    private static var mixedCurrencies: ImportError {
        failure(String(localized: "Die Währungen in der Kontoübersicht stimmen nicht überein. Bitte exportiere jede Währung einzeln."))
    }

    private static func missingAmount(_ line: Int) -> ImportError {
        failure(String(localized: "Eine Transaktion (Textzeile \(line)) hat keinen eindeutigen Betrag mit Saldo."))
    }

    private static func ambiguousYear(_ line: Int) -> ImportError {
        failure(String(localized: "Bei einer Transaktion (Textzeile \(line)) ist das Buchungsjahr nicht eindeutig."))
    }

    private static func invalidDate(_ line: Int) -> ImportError {
        failure(String(localized: "Bei einer Transaktion (Textzeile \(line)) ist das Datum ungültig."))
    }
}
