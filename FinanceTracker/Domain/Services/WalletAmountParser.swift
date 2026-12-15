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
    private static let knownISOCodes: Set<String> = [
        "AED", "AUD", "BGN", "BRL", "CAD", "CHF", "CNY", "CZK", "DKK", "EUR",
        "GBP", "HKD", "HUF", "IDR", "ILS", "INR", "ISK", "JPY", "KRW", "MXN",
        "MYR", "NOK", "NZD", "PHP", "PLN", "RON", "SEK", "SGD", "THB", "TRY",
        "USD", "ZAR"
    ]

    /// Währungen ohne Nachkommastellen: `1,234` / `1.234` ist hier eindeutig 1234.
    private static let zeroDecimalCurrencies: Set<String> = ["JPY", "KRW", "HUF", "ISK"]

    /// Währungen, die das mehrdeutige `$`-Symbol nutzen.
    private static let dollarCurrencies: Set<String> = ["USD", "CAD", "AUD", "NZD", "HKD", "SGD", "MXN"]

    /// Währungen, die das `kr`-Symbol nutzen.
    private static let kroneCurrencies: Set<String> = ["SEK", "NOK", "DKK", "ISK"]

    /// Längere eindeutige Token zuerst, damit z. B. `US$` vor `$` greift.
    private static let explicitSymbolToISO: [(token: String, iso: String)] = [
        ("US$", "USD"),
        ("CA$", "CAD"),
        ("AU$", "AUD"),
        ("HK$", "HKD"),
        ("NZ$", "NZD"),
        ("S$", "SGD"),
        ("SFr.", "CHF"),
        ("SFr", "CHF"),
        ("Fr.", "CHF"),
        ("Kč", "CZK"),
        ("zł", "PLN"),
        ("Ft", "HUF"),
        ("€", "EUR"),
        ("£", "GBP"),
        ("¥", "JPY")
    ]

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
        for entry in explicitSymbolToISO {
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

        // 2. Mehrdeutiges `$`: auf CAD-/AUD-/…-Konten gilt die Kontowährung, sonst USD.
        if working.hasPrefix("$") || working.hasSuffix("$") {
            let rest = (working.hasPrefix("$") ? String(working.dropFirst()) : String(working.dropLast()))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currency = dollarCurrencies.contains(fallbackCurrency.rawValue) ? fallbackCurrency : .usd
            return (rest, currency)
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

    private static func parseStrictPositiveDecimal(
        _ text: String,
        original: String,
        isZeroDecimalCurrency: Bool
    ) throws -> Decimal {
        let groupingSeparators: Set<Character> = [" ", "'", "’"]
        let decimalOrGroupSeparators: Set<Character> = [".", ","]
        let allowed = groupingSeparators.union(decimalOrGroupSeparators)

        guard text.allSatisfy({ ($0.isASCII && $0.isNumber) || allowed.contains($0) }) else {
            throw WalletAmountParseError.unparseable(original)
        }

        // Leerzeichen und (auch typografische) Apostrophe dürfen NUR als gültige
        // Tausendertrenner im Ganzzahlteil stehen – "12 50" wird abgelehnt.
        let compact = try stripValidatedGroupingSeparators(text, original: original)

        let dots = compact.filter { $0 == "." }.count
        let commas = compact.filter { $0 == "," }.count

        let canonical: String
        if dots > 0 && commas > 0 {
            let lastDot = compact.lastIndex(of: ".")!
            let lastComma = compact.lastIndex(of: ",")!
            let decimalSep: Character = lastComma > lastDot ? "," : "."
            let thousandsSep: Character = decimalSep == "," ? "." : ","
            let parts = compact.split(separator: decimalSep, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  isValidThousandsGrouped(String(parts[0]), separator: thousandsSep),
                  !parts[1].isEmpty,
                  parts[1].allSatisfy(\.isNumber),
                  parts[1].count <= 4 else {
                throw WalletAmountParseError.unparseable(original)
            }
            let intDigits = String(parts[0]).replacingOccurrences(of: String(thousandsSep), with: "")
            canonical = "\(intDigits).\(parts[1])"
        } else if dots > 0 || commas > 0 {
            let sep: Character = dots > 0 ? "." : ","
            let parts = compact.split(separator: sep, omittingEmptySubsequences: false)
            if parts.count > 2 {
                guard isValidThousandsGrouped(compact, separator: sep) else {
                    throw WalletAmountParseError.unparseable(original)
                }
                canonical = compact.replacingOccurrences(of: String(sep), with: "")
            } else {
                guard parts.count == 2,
                      !parts[0].isEmpty,
                      !parts[1].isEmpty,
                      parts[0].allSatisfy(\.isNumber),
                      parts[1].allSatisfy(\.isNumber) else {
                    throw WalletAmountParseError.unparseable(original)
                }
                let intPart = String(parts[0])
                let fracPart = String(parts[1])
                if fracPart.count <= 2 {
                    canonical = "\(intPart).\(fracPart)"
                } else if fracPart.count == 3 {
                    if isZeroDecimalCurrency && intPart != "0" && (1...3).contains(intPart.count) {
                        canonical = "\(intPart)\(fracPart)"
                    } else if intPart == "0" {
                        canonical = "\(intPart).\(fracPart)"
                    } else {
                        throw WalletAmountParseError.ambiguousFormat(original)
                    }
                } else {
                    throw WalletAmountParseError.unparseable(original)
                }
            }
        } else {
            guard compact.allSatisfy(\.isNumber) else {
                throw WalletAmountParseError.unparseable(original)
            }
            canonical = compact
        }

        guard let value = Decimal(string: canonical, locale: Locale(identifier: "en_US_POSIX")) else {
            throw WalletAmountParseError.unparseable(original)
        }
        guard value > 0 else {
            throw WalletAmountParseError.nonPositive
        }
        return value
    }

    private static func stripValidatedGroupingSeparators(_ text: String, original: String) throws -> String {
        let groupChars: Set<Character> = [" ", "'", "’"]
        guard text.contains(where: { groupChars.contains($0) }) else {
            return text
        }
        // Nach einem Dezimaltrenner dürfen keine Leerzeichen/Apostrophe vorkommen.
        let decimalIndex = text.lastIndex(where: { $0 == "." || $0 == "," })
        let intSlice: String
        let tailSlice: String
        if let decimalIndex {
            intSlice = String(text[..<decimalIndex])
            tailSlice = String(text[decimalIndex...])
            guard !tailSlice.contains(where: { groupChars.contains($0) }) else {
                throw WalletAmountParseError.unparseable(original)
            }
        } else {
            intSlice = text
            tailSlice = ""
        }

        // Einheitliches Tausender-Zeichen im Ganzzahlteil prüfen (Gruppen von genau 3 Ziffern).
        let usedSeparators = Set(intSlice.filter { groupChars.contains($0) })
        guard usedSeparators.count == 1, let sep = usedSeparators.first else {
            throw WalletAmountParseError.unparseable(original)
        }
        guard isValidThousandsGrouped(intSlice, separator: sep) else {
            throw WalletAmountParseError.unparseable(original)
        }
        let cleanedInt = intSlice.replacingOccurrences(of: String(sep), with: "")
        return cleanedInt + tailSlice
    }

    private static func isValidThousandsGrouped(_ text: String, separator: Character) -> Bool {
        let groups = text.split(separator: separator, omittingEmptySubsequences: false)
        guard groups.count >= 2,
              let first = groups.first,
              (1...3).contains(first.count),
              first.allSatisfy(\.isNumber) else {
            return false
        }
        return groups.dropFirst().allSatisfy { $0.count == 3 && $0.allSatisfy(\.isNumber) }
    }
}
