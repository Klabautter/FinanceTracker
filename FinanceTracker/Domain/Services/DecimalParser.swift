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
        guard var input = numericCore(of: trimmed) else { return nil }

        let hasComma = input.contains(",")
        let hasDot = input.contains(".")

        // Mehrfach-Vorkommen: das LETZTE Trennzeichen ist der Dezimalseparator,
        // alle anderen sind Tausendergruppen und werden entfernt.
        if hasComma && hasDot {
            let lastComma = input.lastIndex(of: ",")!
            let lastDot = input.lastIndex(of: ".")!
            let decimalSeparator: Character = lastComma > lastDot ? "," : "."
            let thousands: Character = decimalSeparator == "," ? "." : ","
            input = input.replacingOccurrences(of: String(thousands), with: "")
            input = input.replacingOccurrences(of: String(decimalSeparator), with: ".")
        } else if let hint, let single = singleSeparator(in: input), single != hint,
                  hint == "," || hint == ".",
                  let tail = input.split(separator: single, omittingEmptySubsequences: false).last,
                  tail.count == 3, tail.allSatisfy(\.isNumber) {
            // Tausendertrenner der Sprache ohne Dezimalanteil („1.500" auf Deutsch).
            input = input.replacingOccurrences(of: String(single), with: "")
        } else if hasComma {
            let parts = input.components(separatedBy: ",")
            if parts.count == 2 {
                input = parts.joined(separator: ".")
            } else {
                input = parts.joined() // Tausenderkommas
            }
        } else if hasDot {
            let parts = input.components(separatedBy: ".")
            if parts.count > 2 {
                input = parts.joined() // Tausenderpunkte
            }
            // Ein Punkt = Dezimaltrenner (SwiftData-Canonical-Form).
        }

        guard !input.isEmpty, input != "-", input != "." else { return nil }
        // Ein Minus nur ganz vorn; „12-3" ist keine Zahl.
        guard !input.dropFirst().contains("-") else { return nil }
        return Decimal(string: input, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Zerlegt die Eingabe in Präfix, Zahlenkern und Suffix und liefert den
    /// Kern samt Vorzeichen („-1234,5"), oder `nil`, wenn die Eingabe Text
    /// enthält, der kein Währungszeichen/-code ist.
    ///
    /// Erlaubt sind vor und hinter der Zahl nur Leerraum, Währungssymbole
    /// („€", „$") oder ein ISO-Code aus drei Großbuchstaben („EUR"); vorn
    /// zusätzlich ein Vorzeichen. Innerhalb der Zahl sind Ziffern, „." und
    /// „," sowie Leerzeichen/Apostrophe als Tausendergruppen erlaubt.
    /// Buchstaben im oder am Zahlenkern („12abc34", „12abc") ergeben `nil`,
    /// statt still zu „1234" bzw. „12" zu werden (Regel 17).
    private static func numericCore(of input: String) -> String? {
        let characters = Array(input)
        func isNumeric(_ character: Character) -> Bool {
            character.isASCII && (character.isNumber || character == "." || character == ",")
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

        var sign = ""
        let signs = prefix.filter { $0 == "-" || $0 == "+" }
        guard signs.count <= 1 else { return nil }
        if let signCharacter = signs.first {
            // Vorzeichen nur am Anfang oder direkt vor der Zahl („-€12", „€-12").
            guard prefix.first == signCharacter || prefix.last == signCharacter else { return nil }
            if signCharacter == "-" { sign = "-" }
            prefix.removeAll { $0 == signCharacter }
        }
        guard isCurrencyAffix(prefix), isCurrencyAffix(suffix) else { return nil }

        var core = String(characters[start...end])
        core.removeAll { $0.isWhitespace || $0 == "'" || $0 == "\u{2019}" }
        guard core.allSatisfy(isNumeric) else { return nil }
        return sign + core
    }

    /// Leer, nur Währungssymbole oder ein ISO-Währungscode („EUR").
    private static func isCurrencyAffix(_ affix: String) -> Bool {
        if affix.isEmpty { return true }
        if affix.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .currencySymbol }) {
            return true
        }
        return affix.count == 3 && affix.allSatisfy { $0.isASCII && $0.isUppercase && $0.isLetter }
    }

    /// Der einzige Trenner der Eingabe, wenn genau einer genau einmal vorkommt.
    private static func singleSeparator(in input: String) -> Character? {
        let separators = input.filter { $0 == "," || $0 == "." }
        return separators.count == 1 ? separators.first : nil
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
