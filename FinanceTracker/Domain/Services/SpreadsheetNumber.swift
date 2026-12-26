import Foundation

/// Tabellen speichern Zahlen binär: 43,27 steht als „43.270000000000003" in
/// der Datei. Gültig sind 15 Stellen.
enum SpreadsheetNumber {
    static func rounded(_ value: Decimal) -> Decimal {
        var value = value
        var result = Decimal()
        let digits = value.significand.description.count
        NSDecimalRound(&result, &value, 15 - (digits + value.exponent), .plain)
        return result
    }
}
