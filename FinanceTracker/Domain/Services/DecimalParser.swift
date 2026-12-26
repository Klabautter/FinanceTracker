import Foundation

/// WP4 (§28-29): Locale-awareer, strikter Decimal-Input-Parser für
/// Edit-Felder. Display-Formatierung (MoneyFormatter) und Edit-Input sind
/// getrennt: dieser Parser akzeptiert reine Zahlen-Eingaben mit de- oder
/// en-Dezimalseparator, nie Währungssymbole als Teil des Werts.
///
/// Finance-Regeln: Unparsebare Werte ergeben `nil` und
/// dürfen niemals still durch Fallbacks ersetzt werden. Der Aufrufer muss
/// bei `nil` den Save blockieren und einen sichtbaren Fehler zeigen.
enum DecimalParser {

    /// Parst eine Betragseingabe zu einem Decimal.
    ///
    /// Akzeptiert: "500", "500,5", "500.5", "1.234,56", "1,234.56",
    /// "1.234.567" (Tausenderpunkte), "1,234,567" (Tausenderkommas),
    /// führende Währungssymbole/Suffixe werden entfernt ("-12,30 €" → -12.30).
    /// Liefert `nil` für leere oder nicht-numerische Eingaben und für Text im
    /// oder an der Zahl ("12abc34", "12abc"), statt Buchstaben still zu
    /// entfernen.
    static func parse(_ raw: String) -> Decimal? {
        parse(raw, decimalSeparator: nil)
    }

    /// Wie `parse(_:)`, aber mit dem Dezimaltrenner der Systemsprache.
    ///
    /// Ein einzelner Trenner, der NICHT der Dezimaltrenner der Sprache ist
    /// und von genau drei Ziffern gefolgt wird, ist ein Tausendertrenner:
    /// auf Deutsch ist „1.500" also 1500, auf Englisch „1,500" ebenso.
    /// Alle anderen Fälle verhalten sich wie ohne Sprachhinweis („0.99"
    /// bleibt auch auf Deutsch 0,99).
    static func parse(_ raw: String, decimalSeparator hint: Character?) -> Decimal? {
        // Typografisches Minus (U+2212) aus angezeigten Beträgen wie „-“ lesen.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2212}", with: "-")
        guard let core = numericCore(of: trimmed),
              let number = normalizedNumber(core.number, decimalSeparator: hint),
              let value = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return core.isNegative ? -value : value
    }

    /// Deutet die Trenner einer Zahl ohne Vorzeichen und Währung:
    /// „1.234,56" → „1234.56". Einzige Stelle, an der entschieden wird, was
    /// Dezimal- und was Tausendertrenner ist, für Eingabefelder und Import.
    ///
    /// - Der letzte von zwei verschiedenen Trennern ist der Dezimaltrenner
    ///   und kommt nur einmal vor; ein wiederholter Trenner gruppiert.
    /// - Ein einzelner Trenner ist der Dezimaltrenner, außer er ist laut
    ///   `hint` der andere und bildet eine Dreiergruppe („1.500" bei Komma).
    ///   Hinter einer führenden Null gibt es keine Tausender („0.125").
    /// - Tausendergruppen, auch mit Leerzeichen oder Apostroph, sind nach
    ///   der ersten immer dreistellig. Sonst `nil` („1.234.56", „12.34.5").
    static func normalizedNumber(_ raw: String, decimalSeparator hint: Character?) -> String? {
        guard let number = joiningSpacedGroups(raw), number.contains(where: \.isASCIIDigit),
              number.allSatisfy({ $0.isASCIIDigit || isSeparator($0) }) else { return nil }

        let separators = number.filter(isSeparator)
        var decimalIndex: String.Index?
        if let last = separators.last {
            let repeats = separators.filter { $0 == last }.count > 1
            let groups: Bool
            if separators.contains(where: { $0 != last }) {
                guard !repeats else { return nil }
                groups = false
            } else {
                let hintIsOther = hint.map { isSeparator($0) && $0 != last } ?? false
                groups = repeats || (hintIsOther && number.first != "0" && number.dropLast(3).last == last)
            }
            decimalIndex = groups ? nil : number.lastIndex(of: last)
        }

        let integerPart = decimalIndex.map { number[..<$0] } ?? number[...]
        let fraction = decimalIndex.map { number[number.index(after: $0)...] } ?? ""
        let thousands = integerPart.split(omittingEmptySubsequences: false, whereSeparator: isSeparator)
        if thousands.count > 1 {
            guard let first = thousands.first, (1...3).contains(first.count),
                  thousands.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let digits = thousands.joined()
        let integerDigits = digits.isEmpty ? "0" : digits
        return fraction.isEmpty ? integerDigits : integerDigits + "." + fraction
    }

    /// „1 234,56" und „1'234.56" ohne ihre Gruppenzeichen. Getrennte Zahlen
    /// werden nicht zu einer verklebt („12 34,5" ergibt `nil`).
    private static func joiningSpacedGroups(_ number: String) -> String? {
        let groups = number.split(omittingEmptySubsequences: false) { $0.isWhitespace || $0 == "'" || $0 == "\u{2019}" }
        guard groups.count > 1 else { return number }
        guard let leading = groups.first, (1...3).contains(leading.count), leading.allSatisfy(\.isNumber),
              let trailing = groups.last, trailing.prefix(while: \.isNumber).count == 3,
              trailing.filter(isSeparator).count <= 1,
              groups.dropFirst().dropLast().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) }) else { return nil }
        return groups.joined()
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character == "," || character == "."
    }

    /// Zerlegt die Eingabe in Präfix, Zahlenkern und Suffix und liefert den
    /// Kern und das Vorzeichen, oder `nil`, wenn die Eingabe Text enthält,
    /// der kein Währungszeichen/-code ist.
    ///
    /// Erlaubt sind vor und hinter der Zahl nur Leerraum, Währungssymbole
    /// („€", „$") oder ein ISO-Code aus drei Großbuchstaben („EUR"); vorn
    /// zusätzlich ein Vorzeichen. Innerhalb der Zahl sind Ziffern, „." und
    /// „," sowie Leerzeichen/Apostrophe als Tausendergruppen erlaubt.
    /// Buchstaben am Zahlenkern („12abc") ergeben `nil`, statt still zu „12"
    /// zu werden (Regel 17); den Kern selbst prüft `normalizedNumber`.
    private static func numericCore(of input: String) -> (number: String, isNegative: Bool)? {
        let characters = Array(input)
        func isNumeric(_ character: Character) -> Bool {
            character.isASCIIDigit || isSeparator(character)
        }
        guard let first = characters.firstIndex(where: \.isASCIIDigit),
              let last = characters.lastIndex(where: \.isASCIIDigit) else { return nil }
        // Trenner direkt vor der ersten bzw. hinter der letzten Ziffer
        // gehören zum Kern („.5", „5."), damit sie nicht als Text gelten.
        var start = first
        while start > 0, isNumeric(characters[start - 1]) { start -= 1 }
        var end = last
        while end + 1 < characters.count, isNumeric(characters[end + 1]) { end += 1 }

        var prefix = String(characters[..<start]).filter { !$0.isWhitespace }
        let suffix = String(characters[(end + 1)...]).filter { !$0.isWhitespace }

        var isNegative = false
        let signs = prefix.filter { $0 == "-" || $0 == "+" }
        guard signs.count <= 1 else { return nil }
        if let signCharacter = signs.first {
            // Vorzeichen nur am Anfang oder direkt vor der Zahl („-€12", „€-12").
            guard prefix.first == signCharacter || prefix.last == signCharacter else { return nil }
            isNegative = signCharacter == "-"
            prefix.removeAll { $0 == signCharacter }
        }
        guard isCurrencyAffix(prefix), isCurrencyAffix(suffix) else { return nil }

        return (String(characters[start...end]), isNegative)
    }

    /// Leer, nur Währungssymbole oder ein ISO-Währungscode („EUR").
    private static func isCurrencyAffix(_ affix: String) -> Bool {
        if affix.isEmpty { return true }
        if affix.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .currencySymbol }) {
            return true
        }
        return affix.count == 3 && affix.allSatisfy { $0.isASCII && $0.isUppercase && $0.isLetter }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

extension Decimal {
    /// Strikter Parser für persistierte Beträge (`Decimal.description`-Form,
    /// z. B. "-12.30"). Akzeptiert ausschließlich `[+-]?[0-9]+(\.[0-9]+)?`.
    ///
    /// `Decimal(string:)` liest nur ein gültiges Präfix: "12abc" wird still
    /// zu 12, "1,5" zu 1. Korrupte Werte dürfen weder als Teilbetrag noch
    /// als 0 erscheinen (Regeln 17 und 23), daher hier `nil`.
    static func strictPersistence(_ raw: String) -> Decimal? {
        var scalars = raw.unicodeScalars[...]
        if let sign = scalars.first, sign == "+" || sign == "-" {
            scalars = scalars.dropFirst()
        }
        var digitsBeforeDot = 0
        var digitsAfterDot = 0
        var sawDot = false
        for scalar in scalars {
            switch scalar {
            case "0"..."9":
                if sawDot { digitsAfterDot += 1 } else { digitsBeforeDot += 1 }
            case "." where !sawDot:
                sawDot = true
            default:
                return nil
            }
        }
        guard digitsBeforeDot > 0, !sawDot || digitsAfterDot > 0 else { return nil }
        guard let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN else { return nil }
        return value
    }
}
