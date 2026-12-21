import Foundation

enum CSVDateParser {
    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let utc = TimeZone(identifier: "UTC")

    private static let formatterBox = DateFormatterBox()

    /// - Parameter monthFirst: Die Datei schreibt Monat vor Tag („10/15/2026",
    ///   US-Banken). Wird pro Datei mit `prefersMonthFirst(in:)` bestimmt.
    static func parse(_ raw: String?, monthFirst: Bool = false) -> Date? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value.removeFirst()
            value.removeLast()
        }

        guard value.contains(where: \.isNumber) else { return nil }
        if value.count <= 12, value.contains(". "), let last = value.split(separator: " ").last,
           last.count == 4, Int(last) != nil {
            value = value.replacingOccurrences(of: ". ", with: ".")
        }
        if value.utf8.count == 8, value.utf8.allSatisfy({ (48...57).contains($0) }),
           let number = Int(value), (1900...2200).contains(number / 10000) {
            return checkedDate(year: number / 10000, month: number / 100 % 100, day: number % 100)
        }
        // Häufigster Pfad ohne wiederholte DateFormatter-Versuche. Nicht
        // passende Zahlen werden nie als andere Reihenfolge neu interpretiert.
        if (6...10).contains(value.utf8.count), let sep = value.first(where: { "./-".contains($0) }) {
            let parts = value.split(separator: sep, omittingEmptySubsequences: false)
            if parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
               let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]) {
                if parts[0].count == 4, parts[1].count <= 2, parts[2].count <= 2 {
                    return checkedDate(year: a, month: b, day: c)
                }
                guard parts[0].count <= 2, parts[1].count <= 2, [2, 4].contains(parts[2].count) else { return nil }
                let us = monthFirst && sep != "."
                return checkedDate(year: parts[2].count == 2 ? 2000 + c : c,
                                   month: us ? a : b, day: us ? b : a)
            }
        }

        // Monatsnamen sind in PDF-Tabellen häufig. Dafür nicht je Buchung
        // erst alle numerischen Formate und Zeitstempel ausprobieren.
        if value.utf8.count <= 32, !value.contains(":"), value.contains(where: \.isLetter),
           let date = parseWithMonthName(value) {
            return date
        }
        let formatters = monthFirst
            ? formatterBox.monthFirstFormatters + formatterBox.dateFormatters
            : formatterBox.dateFormatters
        for formatter in formatters {
            if let date = formatter.date(from: value), formatter.string(from: date) == value {
                return date
            }
        }
        if let date = formatterBox.iso8601.date(from: value)
            ?? formatterBox.iso8601Fractional.date(from: value) {
            return date
        }
        return parseWithMonthName(value)
    }

    struct Order: Sendable {
        var dayFirst = false
        var monthFirst = false
        private var example: String?
        var conflict: Bool { dayFirst && monthFirst }
        var ambiguousExample: String? { dayFirst || monthFirst ? nil : example }

        mutating func observe(_ sample: String) {
            guard sample.contains("/") || sample.contains("-") else { return }
            let token = sample.trimmingCharacters(in: .whitespaces)
                .prefix { !$0.isWhitespace && $0 != "T" }
            let parts = token.split(whereSeparator: { $0 == "/" || $0 == "-" })
            guard parts.count == 3, parts[0].count <= 2, parts[1].count <= 2,
                  [2, 4].contains(parts[2].count), Int(parts[2]) != nil,
                  let a = Int(parts[0]), let b = Int(parts[1]), (1...31).contains(a), (1...31).contains(b) else { return }
            if a > 12, b <= 12 { dayFirst = true }
            if b > 12, a <= 12 { monthFirst = true }
            if a <= 12, b <= 12, a != b, example == nil { example = String(token) }
        }
    }

    static func order(in samples: [String]) -> Order {
        samples.reduce(into: Order()) { $0.observe($1) }
    }

    static func prefersMonthFirst(in samples: [String]) -> Bool {
        let order = order(in: samples)
        return order.monthFirst && !order.conflict
    }

    private static let monthNumbers: [String: Int] = [
        "jan": 1, "januar": 1, "january": 1, "feb": 2, "februar": 2, "february": 2,
        "mar": 3, "marz": 3, "maerz": 3, "march": 3, "apr": 4, "april": 4, "mai": 5, "may": 5,
        "jun": 6, "juni": 6, "june": 6, "jul": 7, "juli": 7, "july": 7, "aug": 8, "august": 8,
        "sep": 9, "sept": 9, "september": 9, "okt": 10, "oct": 10, "oktober": 10, "october": 10,
        "nov": 11, "november": 11, "dez": 12, "dec": 12, "dezember": 12, "december": 12,
        "janvier": 1, "fevrier": 2, "mars": 3, "avril": 4, "juin": 6, "juillet": 7,
        "aout": 8, "septembre": 9, "octobre": 10, "novembre": 11, "decembre": 12,
        "enero": 1, "febrero": 2, "marzo": 3, "abril": 4, "mayo": 5, "junio": 6,
        "julio": 7, "agosto": 8, "septiembre": 9, "octubre": 10, "noviembre": 11, "diciembre": 12,
        "gennaio": 1, "febbraio": 2, "aprile": 4, "maggio": 5, "giugno": 6,
        "luglio": 7, "settembre": 9, "ottobre": 10, "dicembre": 12
    ]

    /// Ausgeschriebene oder abgekürzte Monate, wie sie in Kontoauszügen
    /// stehen: „01 Juli 2024", „12. Okt. 2026", „3 Sept 2026" sowie
    /// englische Reihenfolge „Oct 15, 2026", „December 1, 2026".
    private static func parseWithMonthName(_ value: String) -> Date? {
        let parts = value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard parts.count == 3, parts[2].count == 4, let year = Int(parts[2]) else {
            return nil
        }
        let day: Int
        let month: Int
        if let d = Int(parts[0]), (1...31).contains(d), let m = monthNumbers[parts[1]] {
            day = d
            month = m
        } else if let m = monthNumbers[parts[0]], let d = Int(parts[1]), (1...31).contains(d) {
            day = d
            month = m
        } else {
            return nil
        }
        return checkedDate(year: year, month: month, day: day)
    }

    private static func checkedDate(year: Int, month: Int, day: Int) -> Date? {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc ?? .gmt
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: date) == components else {
            return nil
        }
        return date
    }
}

enum CSVMoneyParser {
    /// Dezimaltrennzeichen einer Datei, aus allen Beträgen einer Spalte
    /// abgeleitet: „-12,30" verrät Komma, „-12.30" Punkt. `nil`, wenn die
    /// Datei es nicht verrät (z. B. nur ganze Zahlen).
    static func decimalSeparator(in samples: [String]) -> Character? {
        var comma = 0
        var dot = 0
        for sample in samples {
            let core = sample.filter { $0.isNumber || $0 == "," || $0 == "." }
            guard let last = core.lastIndex(where: { $0 == "," || $0 == "." }) else { continue }
            let decimals = core[core.index(after: last)...].count
            guard (1...2).contains(decimals) else { continue }
            if core[last] == "," { comma += 1 } else { dot += 1 }
        }
        // Gemischte, aber eindeutige Centbeträge (z. B. aus OCR) je
        // Zeile lesen. Keine Mehrheitsentscheidung für dreistellige Reste.
        if comma > 0 && dot == 0 { return "," }
        if dot > 0 && comma == 0 { return "." }
        return nil
    }

    /// Ein Betrag, dessen einziger Trenner von genau drei Ziffern gefolgt
    /// wird („1.000", „2,500"): ohne Dezimaltrenner der Datei mehrdeutig.
    static func isAmbiguous(_ sample: String) -> Bool {
        let core = sample.filter { $0.isNumber || $0 == "," || $0 == "." }
        let separators = core.filter { $0 == "," || $0 == "." }
        guard separators.count == 1, let separator = separators.first,
              let tail = core.split(separator: separator, omittingEmptySubsequences: false).last else { return false }
        guard tail.count == 3, (5...7).contains(core.count) else { return false }
        return parse(sample, decimalSeparator: ".") != nil && parse(sample, decimalSeparator: ",") != nil
    }

    private static let negativeMarkers: Set<String> = ["S", "D", "DR", "DB", "SOLL", "DEBIT", "DBIT", "AF", "OUT"]
    private static let positiveMarkers: Set<String> = ["H", "C", "CR", "HABEN", "CREDIT", "CRDT", "BIJ", "IN"]
    private static let currencySymbols = CharacterSet(charactersIn: "€$£¥₣₤₹₽₺₩₪₫฿₴₸₱")

    /// Liest einen Geldbetrag streng: Vorzeichen vorn oder hinten („12,50-"),
    /// Klammern als Minus („(120.50)"), Soll/Haben-Kennzeichen („45,10 S"),
    /// Währungszeichen und -codes werden ignoriert. Tausendertrenner müssen
    /// Dreiergruppen bilden: „15.10.2026" ist kein Betrag. Alles andere
    /// ergibt `nil` statt eines geratenen Werts.
    ///
    /// - Parameter decimalSeparator: Dezimaltrennzeichen der Datei, falls
    ///   bekannt. Ohne Angabe gilt ein einzelnes Trennzeichen als Dezimal-
    ///   trenner (wie bisher), mit Angabe ist „2.000" in einer Komma-Datei
    ///   zweitausend.
    static func parse(_ raw: String?, decimalSeparator: Character? = nil) -> Decimal? {
        guard let original = raw else { return nil }
        var value = original
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        var negative = false
        var positive = false
        if value.contains("$") {
            value = replacingDollarPrefixes(value.uppercased())
        }

        // Keine getrennten Zahlen oder Textstücke zu einem Betrag verkleben.
        if let first = value.firstIndex(where: \.isNumber), let last = value.lastIndex(where: \.isNumber) {
            let digits = value[first...last]
            if digits.contains(where: { !$0.isNumber && $0 != "," && $0 != "." }) {
                let groups = digits.split(omittingEmptySubsequences: false) { $0.isWhitespace || $0 == "'" || $0 == "’" }
                guard let leading = groups.first, (1...3).contains(leading.count), leading.allSatisfy(\.isNumber),
                      let trailing = groups.last, groups.count >= 2,
                      groups.dropFirst().dropLast().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) }),
                      trailing.prefix(while: \.isNumber).count == 3,
                      trailing.filter({ $0 == "," || $0 == "." }).count <= 1,
                      trailing.allSatisfy({ $0.isNumber || $0 == "," || $0 == "." }) else { return nil }
            }
        }

        // Buchstaben: Währungscodes ignorieren, Soll/Haben auswerten, sonst ungültig.
        let letterRuns = value.split(whereSeparator: { !$0.isLetter }).map { String($0).uppercased() }
        for run in letterRuns {
            if knownCodes.contains(run) {
                continue
            }
            if negativeMarkers.contains(run) { negative = true; continue }
            if positiveMarkers.contains(run) { positive = true; continue }
            return nil
        }
        value = String(value.unicodeScalars.filter {
            !CharacterSet.letters.contains($0) && !currencySymbols.contains($0)
        }.map(Character.init))
        // Leerzeichen und Hochkommata als Tausendertrenner („1 234,56", „1'234.56", „1’234.56").
        value = value.filter { !$0.isWhitespace && $0 != "'" && $0 != "’" && $0 != "\u{00A0}" && $0 != "\u{202F}" }

        if value.hasPrefix("("), value.hasSuffix(")") {
            negative = true
            value = String(value.dropFirst().dropLast())
        }
        if let first = value.first, first == "-" || first == "+" {
            if first == "-" { negative = true } else { positive = true }
            value.removeFirst()
        }
        if let last = value.last, last == "-" || last == "+" {
            if last == "-" { negative = true } else { positive = true }
            value.removeLast()
        }

        guard !(negative && positive), !value.isEmpty,
              value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") }),
              value.first?.isNumber == true || value.first == "." || value.first == ",",
              value.last?.isNumber == true else { return nil }

        guard let normalized = normalizedNumber(value, decimalSeparator: decimalSeparator),
              let number = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return negative ? -number : number
    }

    /// „1.234,56" → „1234.56". Prüft, dass Tausendergruppen dreistellig sind.
    private static func normalizedNumber(_ value: String, decimalSeparator hint: Character?) -> String? {
        let commas = value.filter { $0 == "," }.count
        let dots = value.filter { $0 == "." }.count

        let decimal: Character?
        switch (commas, dots) {
        case (0, 0):
            decimal = nil
        case (_, 0) where commas > 1, (0, _) where dots > 1:
            decimal = nil // nur Tausendertrenner
        case (1, 0), (0, 1):
            let separator: Character = commas == 1 ? "," : "."
            // Nur Dreiergruppen sind sowohl Dezimal- als auch Tausenderstellen.
            if let hint, value.dropLast(3).last == separator {
                decimal = separator == hint ? separator : nil
            } else {
                decimal = separator
            }
        default:
            // Beide vorhanden: das letzte ist der Dezimaltrenner, und es darf nur einmal vorkommen.
            guard let last = value.last(where: { $0 == "," || $0 == "." }),
                  value.filter({ $0 == last }).count == 1 else { return nil }
            decimal = last
        }

        var integerPart = value
        var fraction = ""
        if let decimal, let index = value.lastIndex(of: decimal) {
            integerPart = String(value[..<index])
            fraction = String(value[value.index(after: index)...])
            guard !fraction.isEmpty, fraction.allSatisfy(\.isNumber) else { return nil }
        }
        let groups = integerPart.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "." })
        if groups.count > 1 {
            guard let first = groups.first, (1...3).contains(first.count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let digits = groups.joined()
        let integerDigits = digits.isEmpty ? "0" : digits
        return fraction.isEmpty ? integerDigits : integerDigits + "." + fraction
    }

    /// Die Kontowährung gilt nur ohne Währungsangabe. Widersprüche zwischen
    /// Spalte, Betrag und Überschrift müssen in der Vorschau sichtbar sein.
    static func parseMoney(
        _ amountRaw: String?,
        currencyRaw: String?,
        fallback: CurrencyCode,
        headerCurrency: CurrencyCode? = nil,
        decimalSeparator: Character? = nil
    ) -> Money? {
        guard let amount = parse(amountRaw, decimalSeparator: decimalSeparator),
              let currency = resolveCurrency(amountRaw, currencyRaw: currencyRaw,
                                             headerCurrency: headerCurrency, fallback: fallback) else { return nil }
        return Money(amount: amount, currency: currency)
    }

    private static let knownCodes = Set(Locale.Currency.isoCurrencies.map(\.identifier))
        .union(["BTC", "ETH", "USDT", "USDC"]).subtracting(["XXX", "XTS"])
    private static let dollarPrefixes = [
        ("US$", "USD"), ("CA$", "CAD"), ("AU$", "AUD"), ("NZ$", "NZD"),
        ("HK$", "HKD"), ("C$", "CAD"), ("A$", "AUD"), ("S$", "SGD"), ("R$", "BRL")
    ]
    private static let symbols: [Character: String] = [
        "€": "EUR", "£": "GBP", "$": "USD", "₹": "INR", "₽": "RUB", "₺": "TRY",
        "₩": "KRW", "₪": "ILS", "₫": "VND", "฿": "THB", "₴": "UAH", "₸": "KZT", "₱": "PHP"
    ]

    private static func replacingDollarPrefixes(_ raw: String) -> String {
        var text = raw
        for (prefix, code) in dollarPrefixes where text.contains(prefix) {
            text = text.replacingOccurrences(of: prefix, with: " " + code + " ")
        }
        return text
    }

    static func columnCurrency(_ raw: String) -> CurrencyCode? {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if code == "EURO" { return .eur }
        if code.count == 1, let c = code.first, let currency = symbols[c] { return CurrencyCode(currency) }
        return knownCodes.contains(code) ? CurrencyCode(code) : nil
    }

    static func resolveCurrency(_ amountRaw: String?, currencyRaw: String?, headerCurrency: CurrencyCode?,
                                fallback: CurrencyCode) -> CurrencyCode? {
        let field = currencyRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let column = field == "$" ? dollarCurrency(headerCurrency ?? fallback) : columnCurrency(field)
        guard field.isEmpty || column != nil else { return nil }
        if let column, let headerCurrency, column != headerCurrency { return nil }
        let explicit = column ?? headerCurrency
        guard let text = amountRaw, text.contains(where: { $0.isLetter || $0.unicodeScalars.contains(where: currencySymbols.contains) }) else {
            return explicit ?? fallback
        }
        var codes = currencyCodes(in: text, context: explicit ?? fallback)
        if text.contains("¥") {
            let code = (explicit ?? codes.first.map(CurrencyCode.init) ?? fallback).rawValue
            guard ["CNY", "JPY"].contains(code) else { return nil }
            codes.insert(code)
        }
        if text.contains("₤") || text.contains("₣") { return nil }
        if let explicit { codes.insert(explicit.rawValue) }
        guard codes.count <= 1 else { return nil }
        return codes.first.map(CurrencyCode.init) ?? fallback
    }

    static func dollarCurrency(_ context: CurrencyCode) -> CurrencyCode {
        ["USD", "CAD", "AUD", "NZD", "HKD", "SGD"].contains(context.rawValue) ? context : .usd
    }

    static func currencyCodes(in text: String, context: CurrencyCode = .usd) -> Set<String> {
        var upper = text.uppercased()
        if upper.contains("$") { upper = replacingDollarPrefixes(upper) }
        var found = Set(upper.compactMap { $0 == "$" ? nil : symbols[$0] })
        for token in upper.split(whereSeparator: { !$0.isLetter }) {
            if knownCodes.contains(String(token)) { found.insert(String(token)) }
        }
        if upper.contains("$") {
            let code = found.count == 1 ? found.first.map(CurrencyCode.init) : nil
            found.insert(dollarCurrency(code ?? context).rawValue)
        }
        return found
    }

    static func statedCurrency(in text: String) -> CurrencyCode? {
        let found = currencyCodes(in: text)
        return found.count == 1 ? found.first.map(CurrencyCode.init) : nil
    }

}


final class DateFormatterBox: @unchecked Sendable {
    let dateFormatters: [DateFormatter]
    let monthFirstFormatters: [DateFormatter]
    let iso8601: ISO8601DateFormatter
    let iso8601Fractional: ISO8601DateFormatter

    init() {
        let formats = [
            "dd.MM.yyyy",
            "dd.MM.yyyy HH:mm",
            "dd.MM.yyyy HH:mm:ss",
            "yyyy-MM-dd",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss 'UTC'",
            "yyyy-MM-dd HH:mm:ss 'GMT'",
            "dd/MM/yyyy", "dd/MM/yyyy HH:mm", "dd/MM/yyyy HH:mm:ss", "d/M/yyyy HH:mm:ss",
            "yyyyMMdd HH:mm:ss", "yyyy/MM/dd HH:mm:ss", "dd-MM-yyyy HH:mm:ss",
            "dd.MM.yy",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "dd.MM.yyyy, HH:mm",
            "dd-MM-yyyy",
            "yyyy/MM/dd",
            // Tag und Monat ohne führende Null („1.9.2026").
            "d.M.yyyy",
            "d.M.yy",
            "d/M/yyyy"
        ]
        dateFormatters = Self.makeFormatters(formats)
        monthFirstFormatters = Self.makeFormatters([
            "MM/dd/yyyy", "M/d/yyyy", "MM/dd/yy", "M/d/yy",
            "MM/dd/yyyy HH:mm", "MM/dd/yyyy HH:mm:ss", "MM-dd-yyyy"
        ])

        iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime]
        iso8601Fractional = ISO8601DateFormatter()
        iso8601Fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    private static func makeFormatters(_ formats: [String]) -> [DateFormatter] {
        let posix = Locale(identifier: "en_US_POSIX")
        let utc = TimeZone(identifier: "UTC")
        return formats.map { format in
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = posix
            formatter.timeZone = utc
            formatter.isLenient = false
            if format.contains("yy") && !format.contains("yyyy") {
                formatter.twoDigitStartDate = Self.referenceDate
            }
            return formatter
        }
    }

    private static let referenceDate: Date = {
        var components = DateComponents()
        components.year = 2000
        components.month = 1
        components.day = 1
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }()
}
