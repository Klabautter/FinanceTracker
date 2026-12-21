import Foundation

enum CSVDetection {
    static let candidateDelimiters: [Character] = [",", ";", "\t", "|"]

    /// Wertet nur Feldgrenzen außerhalb von Anführungszeichen aus. Eine
    /// durchgehende Spaltenzahl wiegt mehr als viele Dezimal-Kommas im Text.
    static func detectDelimiter(in content: String) -> Character {
        let sample = content.prefix(65_536)
        if sample.prefix(4).lowercased() == "sep=", let explicit = sample.dropFirst(4).first,
           candidateDelimiters.contains(explicit) { return explicit }

        var best: Character = ","
        var bestScore = (0, 0, 0)
        for delimiter in candidateDelimiters {
            var counts: [Int] = []
            var count = 0
            var quoted = false
            var fieldStart = true
            for char in sample {
                if char == "\"", quoted || fieldStart {
                    quoted.toggle()
                    fieldStart = !quoted
                } else if !quoted, char == delimiter {
                    count += 1
                    fieldStart = true
                } else if !quoted, char.isNewline {
                    counts.append(count)
                    if counts.count == 64 { break }
                    count = 0
                    fieldStart = true
                } else {
                    fieldStart = false
                }
            }
            if counts.count < 64 { counts.append(count) }
            var frequencies: [Int: Int] = [:]
            for count in counts where count > 0 { frequencies[count, default: 0] += 1 }
            for (width, frequency) in frequencies {
                let first = counts.first == width
                let score = (2 * frequency + (first ? 3 : 0) + (quoted && first ? 2 : 0), first ? 1 : 0, width)
                if score > bestScore { bestScore = score; best = delimiter }
            }
        }
        return best
    }

    /// Vergleichsform einer Spaltenüberschrift: klein, ohne Umlaut-Punkte,
    /// Satz- und Trennzeichen als Leerzeichen („Betrag (EUR)" → „betrag eur",
    /// „transaction_id" → „transaction id").
    static func comparisonKey(_ header: String) -> String {
        header
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func normalizedHeaders(_ headers: [String]) -> [String] {
        headers.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
        }
    }

    static func containsAll(_ headers: [String], required: Set<String>) -> Bool {
        let normalized = Set(normalizedHeaders(headers))
        return required.isSubset(of: normalized)
    }
}
