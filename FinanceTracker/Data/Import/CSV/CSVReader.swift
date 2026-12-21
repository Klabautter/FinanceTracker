import Foundation

struct CSVDocument: Equatable, Sendable {
    let headers: [String]
    let records: [[String]]

    private let indices: [String: Int]

    init(headers: [String], records: [[String]]) {
        self.headers = headers
        self.records = records
        var indices: [String: Int] = [:]
        for (index, header) in headers.enumerated() {
            let key = header.trimmingCharacters(in: .whitespaces).lowercased()
            let first = indices[key] ?? index
            indices[key] = first
            indices[header] = first
        }
        self.indices = indices
    }

    var recordCount: Int { records.count }

    func recordDictionaries() -> [[String: String]] {
        records.map { record in
            var dictionary: [String: String] = [:]
            for (index, header) in headers.enumerated() where index < record.count {
                dictionary[header] = record[index]
            }
            return dictionary
        }
    }

    func value(_ header: String, in record: [String]) -> String? {
        guard let index = indices[header] ?? indices[header.trimmingCharacters(in: .whitespaces).lowercased()],
              index < record.count else { return nil }
        return record[index]
    }
}

enum CSVReadError: Error, Equatable {
    case emptyInput
    case noHeaderRow
    /// Ein Anführungszeichen wird bis zum Dateiende nicht geschlossen: der
    /// Rest der Datei landete sonst still in einem einzigen Feld (#18).
    case unterminatedQuote(record: Int)
}

enum CSVReader {
    static func parse(_ data: Data) throws -> CSVDocument {
        try parse(text(from: data))
    }

    /// Dekodiert die Datei als UTF-8; ältere Bankexporte (Windows-1252 /
    /// ISO-8859-1) sind kein gültiges UTF-8 und werden dann in ihrer
    /// Kodierung gelesen, damit Umlaute erhalten bleiben.
    static func text(from data: Data) -> String {
        // Excel exportiert Unicode-Text oft als UTF-16. Ohne BOM nur bei
        // eindeutigem Muster der Nullbytes, nie durch verlustbehaftetes Raten.
        let prefix = data.prefix(256)
        if prefix.starts(with: [0xFF, 0xFE]) || prefix.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16) ?? ""
        }
        if prefix.count >= 8, prefix.contains(0), data.count.isMultiple(of: 2) {
            var zeros = [0, 0]
            for (i, byte) in prefix.enumerated() where byte == 0 { zeros[i % 2] += 1 }
            if max(zeros[0], zeros[1]) > prefix.count / 4, min(zeros[0], zeros[1]) == 0 {
                return String(data: data, encoding: zeros[0] == 0 ? .utf16LittleEndian : .utf16BigEndian) ?? ""
            }
        }
        var content = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        if content.hasPrefix("\u{FEFF}") {
            content.removeFirst()
        }
        return content
    }

    static func parse(_ content: String) throws -> CSVDocument {
        let records = try parseRows(content)
        guard let headerRow = records.first, !headerRow.isEmpty else {
            throw CSVReadError.noHeaderRow
        }

        return CSVDocument(
            headers: headerRow.map { $0.trimmingCharacters(in: .whitespaces) },
            records: Array(records.dropFirst())
        )
    }

    /// Alle Zeilen der Datei ohne Annahme, welche davon die Überschrift ist.
    static func parseRows(_ data: Data) throws -> [[String]] {
        try parseRows(text(from: data))
    }

    static func parseRows(_ content: String) throws -> [[String]] {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CSVReadError.emptyInput
        }

        let delimiter = CSVDetection.detectDelimiter(in: content)

        var records: [[String]] = []
        var fields: [String] = []
        var field = ""
        var inQuotes = false
        // Anführungszeichen öffnen nur am Feldanfang ein Feld in Anführung;
        // mitten im Wert („Monitor 27\"") sind sie ein normales Zeichen.
        var fieldStarted = false
        var index = content.startIndex
        if content.prefix(5).lowercased() == "sep=" + String(delimiter),
           let end = content.firstIndex(where: \.isNewline), content[..<end].count == 5 {
            index = content.index(after: end)
        }

        func endField() {
            fields.append(field)
            field.removeAll(keepingCapacity: true)
            fieldStarted = false
        }

        func endRecord() {
            endField()
            let isBlankLine = fields.count == 1 && fields[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !isBlankLine {
                records.append(fields)
            }
            fields.removeAll(keepingCapacity: true)
        }

        while index < content.endIndex {
            if fields.isEmpty && field.isEmpty && records.count.isMultiple(of: 256) { try Task.checkCancellation() }
            let char = content[index]

            if inQuotes {
                if char == "\"" {
                    let next = content.index(after: index)
                    if next < content.endIndex && content[next] == "\"" {
                        field.append("\"")
                        index = content.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                        index = next
                        continue
                    }
                } else {
                    field.append(char)
                    index = content.index(after: index)
                    continue
                }
            }

            switch char {
            case "\"" where !fieldStarted:
                inQuotes = true
                fieldStarted = true
                index = content.index(after: index)

            case delimiter:
                endField()
                index = content.index(after: index)

            case "\r\n":
                endRecord()
                index = content.index(after: index)

            case "\r":
                endRecord()
                index = content.index(after: index)

            case "\n":
                endRecord()
                index = content.index(after: index)

            default:
                field.append(char)
                fieldStarted = true
                index = content.index(after: index)
            }
        }

        if inQuotes {
            throw CSVReadError.unterminatedQuote(record: records.count + 1)
        }
        if !field.isEmpty || !fields.isEmpty {
            endRecord()
        }

        return records
    }
}
