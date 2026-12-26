import Foundation

/// Zahlenformate einer Arbeitsmappe. Excel speichert ein Datum als Zahl der
/// Tage seit 1900 (oder 1904); erst das Format der Zelle sagt, dass die Zahl
/// ein Datum ist.
struct XLSXNumberFormats: Sendable {
    enum Kind: Sendable, Equatable {
        case number
        /// Datum, auch mit Uhrzeit.
        case date
        case time

        /// Fest vergebene Formate. 27–36 und 50–58 sind die ostasiatischen
        /// Datumsformate. 46 ist eine Dauer, keine Uhrzeit.
        init(builtInID id: Int) {
            switch id {
            case 14...17, 22, 27...36, 50...58: self = .date
            case 18...21, 45, 47: self = .time
            default: self = .number
            }
        }

        /// Eigenes Format wie „dd.mm.yyyy hh:mm" oder „#,##0.00 \"USD\"".
        init(code: String) {
            var text = code
            for (pattern, replacement) in Self.simplifications {
                text = text.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
            }
            // Der erste Abschnitt gilt für positive Zahlen.
            let format = (text.split(separator: ";", omittingEmptySubsequences: false).first ?? "").lowercased()
            func contains(_ characters: String) -> Bool { format.contains(where: characters.contains) }
            if contains("0#?@~") {
                self = .number
            } else if contains("yd") {
                self = .date
            } else if contains("hs") {
                self = .time
            } else {
                // „m" allein ist ein Monat, neben Stunde oder Sekunde Minuten.
                self = contains("m") ? .date : .number
            }
        }

        private static let simplifications: [(String, String)] = [
            // Sekundenbruchteile sind keine Ziffernplätze einer Zahl.
            (#"s\\?\.0+"#, "s"),
            // Wörtlicher Text, Füll- und Abstandszeichen.
            (#""[^"]*""#, ""), (#"[\\_*]."#, ""),
            // Dauer („[h]:mm"): eine Menge, kein Zeitpunkt.
            (#"\[(h+|m+|s+)\]"#, "~"),
            // Farben, Bedingungen, Währungen und Sprachen.
            (#"\[[^\]]*\]"#, ""),
            ("AM/PM|A/P", "")
        ]
    }

    private let cellFormats: [Kind]
    private let uses1904Dates: Bool

    init(cellFormats: [Kind] = [], uses1904Dates: Bool = false) {
        self.cellFormats = cellFormats
        self.uses1904Dates = uses1904Dates
    }

    /// Text einer Zahlenzelle: „2026-10-15", „2026-10-15 14:30:00",
    /// „14:30:00" oder die Zahl. Eine Zahl, die im Datumsformat keinen Tag
    /// ergibt, bleibt stehen und fällt beim Lesen der Zeile auf.
    func text(forNumber raw: String, style: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = cellFormats.indices.contains(style) ? cellFormats[style] : .number
        switch kind {
        case .number: return Self.plainNumber(trimmed)
        case .date: return Double(trimmed).flatMap { dateText($0) } ?? trimmed
        case .time: return Double(trimmed).flatMap { timeText($0) } ?? trimmed
        }
    }

    private static let secondsPerDay = 86_400

    private static func split(_ serial: Double) -> (day: Int, second: Int)? {
        // 2958465 ist der 31.12.9999, das letzte Datum einer Tabelle.
        guard serial >= 0, serial < 2_958_466 else { return nil }
        let seconds = Int((serial * Double(secondsPerDay)).rounded())
        return (seconds / secondsPerDay, seconds % secondsPerDay)
    }

    private func dateText(_ serial: Double) -> String? {
        guard let (day, second) = Self.split(serial), let base = baseDay(for: day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = Date(timeIntervalSince1970: Double((base + day) * Self.secondsPerDay))
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else { return nil }
        let text = String(format: "%04d-%02d-%02d", year, month, dayOfMonth)
        return second == 0 ? text : text + " " + Self.clock(second)
    }

    private func timeText(_ serial: Double) -> String? {
        Self.split(serial).map { Self.clock($0.second) }
    }

    /// Tag 0 der Zählung, in Tagen seit 1970. Die Zählung ab 1900 enthält
    /// den 29.02.1900 (Tag 60), den es nie gab: Davor liegt sie einen Tag
    /// anders, und für Tag 0 und Tag 60 gibt es kein Datum.
    private func baseDay(for day: Int) -> Int? {
        if uses1904Dates { return -24_107 }
        switch day {
        case 0, 60: return nil
        case ..<60: return -25_568
        default: return -25_569
        }
    }

    private static func clock(_ second: Int) -> String {
        String(format: "%02d:%02d:%02d", second / 3600, second / 60 % 60, second % 60)
    }

    /// Tabellen speichern Zahlen binär: 43,27 steht als „43.270000000000003"
    /// in der Datei, Kleines als „1.5E-3". Gültig sind 15 Stellen. Ganze
    /// Zahlen (etwa Kennungen) bleiben, wie sie sind.
    private static func plainNumber(_ raw: String) -> String {
        guard raw.contains(where: { ".eE".contains($0) }), Double(raw) != nil,
              var value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")) else { return raw }
        let digits = value.significand.description.count
        let scale = 15 - (digits + value.exponent)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, scale, .plain)
        return rounded.description
    }
}
