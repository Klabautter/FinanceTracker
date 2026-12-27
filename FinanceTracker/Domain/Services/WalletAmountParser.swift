import Foundation

enum WalletAmountParseError: Error, Equatable, Sendable {
    case empty
    case nonPositive
    case ambiguousFormat(String)
    case unparseable(String)
}

/// Strenger Parser für Beträge aus Apple-Wallet-/Kurzbefehle-Automationen.
///
/// Akzeptiert typische lokale und fremdwährungsbezogene Textformate
/// (z. B. `12,50 €`, `-€12.50`, `1.234,56 €`, `USD 7.44`, `7,44 $`,
/// `CHF 1’234.50`, `¥1,234`, `125,00 kr`).
/// Unlesbare, leere, nicht-positive oder mehrdeutige Angaben werfen immer
/// statt still als `0` durchzugehen (AGENTS #3, #17).
enum WalletAmountParser {
    static let knownISOCodes: Set<String> = [
        "AED", "AUD", "BGN", "BRL", "CAD", "CHF", "CNY", "CZK", "DKK", "EUR",
        "GBP", "HKD", "HUF", "IDR", "ILS", "INR", "ISK", "JPY", "KRW", "MXN",
        "MYR", "NOK", "NZD", "PHP", "PLN", "RON", "SEK", "SGD", "THB", "TRY",
        "USD", "ZAR"
    ]

    /// Währungen ohne Nachkommastellen: `1,234` / `1.234` ist hier eindeutig 1234.
    private static let zeroDecimalCurrencies: Set<String> = ["JPY", "KRW", "HUF", "ISK"]

    /// Währungen, die das `kr`-Symbol nutzen.
    private static let kroneCurrencies: Set<String> = ["SEK", "NOK", "DKK", "ISK"]

    /// Landesübliche Kürzel, die nur in Zahlungsmitteilungen vorkommen.
    private static let abbreviations: [(token: String, iso: String)] = [
        ("SFr.", "CHF"), ("SFr", "CHF"), ("Fr.", "CHF"), ("Kč", "CZK"), ("zł", "PLN"), ("Ft", "HUF")
    ]

    /// Eindeutige Zeichen und Kürzel, längere zuerst („US$" vor „S$").
    static let explicitSymbols: [(token: String, iso: String)] =
        (CurrencySymbols.prefixed.map { ($0.symbol, $0.code) } + abbreviations
            + CurrencySymbols.unique.map { (String($0.key), $0.value) })
            .sorted { ($0.token.count, $0.token) > ($1.token.count, $1.token) }

    static func parse(
        text: String?,
        fallbackCurrency: CurrencyCode
    ) throws -> Money {
        let raw = (text ?? "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw WalletAmountParseError.empty }

        // Optionales Vorzeichen vor dem Währungssymbol zulassen (z. B. "-€12.50" oder "- 12,50 €").
        var working = raw
        if let first = working.first, first == "-" || first == "−" || first == "+" {
            working = String(working.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !working.isEmpty else { throw WalletAmountParseError.unparseable(raw) }

        let (numericCandidate, detectedCurrency) = extractCurrency(from: working, fallbackCurrency: fallbackCurrency)
        let resolvedCurrency = detectedCurrency ?? fallbackCurrency

        var cleaned = numericCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
        // Optionales Vorzeichen nach dem Währungssymbol zulassen (z. B. "€-12.50" oder "USD -7.44").
        if let first = cleaned.first, first == "-" || first == "−" || first == "+" {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else { throw WalletAmountParseError.unparseable(raw) }

        let amount = try parseStrictPositiveDecimal(
            cleaned,
            original: raw,
            isZeroDecimalCurrency: zeroDecimalCurrencies.contains(resolvedCurrency.rawValue)
        )
        return Money(amount: amount, currency: resolvedCurrency)
    }

    private static func extractCurrency(
        from input: String,
        fallbackCurrency: CurrencyCode
    ) -> (remainder: String, currency: CurrencyCode?) {
        let working = input

        // 1. Eindeutige Währungssymbole am Anfang oder Ende.
        for entry in explicitSymbols {
            if working.hasPrefix(entry.token) {
                let rest = String(working.dropFirst(entry.token.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (rest, CurrencyCode(entry.iso))
            }
            if working.hasSuffix(entry.token) {
                let rest = String(working.dropLast(entry.token.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (rest, CurrencyCode(entry.iso))
            }
        }

        // 2. Mehrdeutige Zeichen: Auf CAD-/AUD-/…-Konten gilt die Kontowährung, sonst USD bzw. JPY.
        if working.hasPrefix("$") || working.hasSuffix("$") {
            let rest = (working.hasPrefix("$") ? String(working.dropFirst()) : String(working.dropLast()))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest, CurrencySymbols.dollar(in: fallbackCurrency))
        }
        if working.hasPrefix("¥") || working.hasSuffix("¥") {
            let rest = (working.hasPrefix("¥") ? String(working.dropFirst()) : String(working.dropLast()))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (rest, fallbackCurrency.rawValue == "CNY" ? fallbackCurrency : CurrencyCode("JPY"))
        }

        // 3. Nordische Kronen (`kr` / `kr.`): eindeutig, wenn das Konto eine Kronen-Währung führt.
        let lower = working.lowercased()
        for krToken in ["kr.", "kr"] {
            if lower.hasSuffix(krToken) {
                let rest = String(working.dropLast(krToken.count))
                if let last = rest.last, !last.isLetter, kroneCurrencies.contains(fallbackCurrency.rawValue) {
                    return (rest.trimmingCharacters(in: .whitespacesAndNewlines), fallbackCurrency)
                }
            }
            if lower.hasPrefix(krToken) {
                let rest = String(working.dropFirst(krToken.count))
                if let first = rest.first, !first.isLetter, kroneCurrencies.contains(fallbackCurrency.rawValue) {
                    return (rest.trimmingCharacters(in: .whitespacesAndNewlines), fallbackCurrency)
                }
            }
        }

        // 4. 3-stellige ISO-Codes als Prefix oder Suffix (z. B. "USD 7.44" oder "7,44 CHF").
        let upper = working.uppercased()
        for code in knownISOCodes {
            if upper.hasPrefix(code) {
                let rest = working.dropFirst(code.count)
                if let first = rest.first, !first.isLetter {
                    return (String(rest).trimmingCharacters(in: .whitespacesAndNewlines), CurrencyCode(code))
                }
            }
            if upper.hasSuffix(code) {
                let rest = working.dropLast(code.count)
                if let last = rest.last, !last.isLetter {
                    return (String(rest).trimmingCharacters(in: .whitespacesAndNewlines), CurrencyCode(code))
                }
            }
        }

        return (working, nil)
    }

    /// Strenger als die Eingabefelder: Ein Kurzbefehl kann nicht nachfragen,
    /// deshalb wird „1.234" ohne weiteren Hinweis abgelehnt statt gedeutet.
    private static func parseStrictPositiveDecimal(
        _ text: String,
        original: String,
        isZeroDecimalCurrency: Bool
    ) throws -> Decimal {
        guard let first = text.first, let last = text.last, first.isNumber, last.isNumber else {
            throw WalletAmountParseError.unparseable(original)
        }
        let separators = text.filter { ".,".contains($0) }
        var groupsAreThousands = false
        if separators.count == 1, let separator = separators.first, text.dropLast(3).last == separator {
            let integerPart = text.dropLast(4)
            if isZeroDecimalCurrency, integerPart != "0", (1...3).contains(integerPart.count) {
                groupsAreThousands = true
            } else if integerPart != "0" {
                throw WalletAmountParseError.ambiguousFormat(original)
            }
        }
        // Der „andere" Dezimaltrenner macht den einzigen Trenner zum Tausendertrenner.
        let decimalSeparator: Character? = groupsAreThousands ? (separators.first == "." ? "," : ".") : nil
        guard let number = DecimalParser.normalizedNumber(text, decimalSeparator: decimalSeparator),
              let value = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) else {
            throw WalletAmountParseError.unparseable(original)
        }
        let fractionDigits = number.split(separator: ".").dropFirst().first?.count ?? 0
        guard fractionDigits <= 2 || (fractionDigits <= 4 && separators.count > 1)
                || (fractionDigits == 3 && number.hasPrefix("0.")) else {
            throw WalletAmountParseError.unparseable(original)
        }
        guard value > 0 else { throw WalletAmountParseError.nonPositive }
        return value
    }
}
