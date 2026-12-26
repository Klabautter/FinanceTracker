import Foundation

struct StatementPage: Sendable, Equatable, Identifiable {
    enum Status: Sendable, Equatable {
        case table, verifiedBalance, inferred, continuation, blank, notes, unclear, unreadable
    }
    let id: Int
    var status: Status = .unclear
    var firstRow = 0
    var rowCount = 0
    var usedOCR = false
    var expandedContent = false
    var paginationMismatch = false
    var lowConfidence = false
    var needsReview: Bool { expandedContent || paginationMismatch || usedOCR || lowConfidence || status == .unclear || status == .unreadable || status == .inferred }
}

struct ExtractedStatement: Sendable {
    let rows: [[String]]
    let lines: [String]
    let pages: [StatementPage]

    var csvText: String {
        rows.map { row in
            row.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ";")
        }.joined(separator: "\n")
    }
}

enum ImportProgress: Sendable, Equatable {
    case reading
    case pdf(page: Int, total: Int, ocr: Bool)
    case parsing
    case matching(completed: Int, total: Int)
}

/// Die Aufbereitung gehört genau einer Vorschau. Die Originaldaten bleiben
/// für Fingerprint und Herkunft erhalten, der Provider erhält die Tabelle.
struct StatementSource: Sendable {
    typealias Progress = @Sendable (ImportProgress) -> Void
    let original: ImportFile
    let fileHash: String
    let normalized: ImportFile
    let table: StatementTable?
    let lines: [String]
    let pages: [StatementPage]
    let formatKey: String?
    let inferredDirection: Bool
    private(set) var reviewTextLayout = false

    /// - Parameter roundsSpreadsheetNumbers: siehe `XLSXConverter.csvText`.
    init(_ file: ImportFile, roundsSpreadsheetNumbers: Bool = true, progress: Progress = { _ in }) throws {
        original = file
        fileHash = ImportBatch.fileHash(of: file.data)
        let rows: [[String]]
        if PDFStatementConverter.isPDF(file.data) {
            do {
                let pdf = try PDFStatementConverter.extract(from: file.data, progress: progress)
                normalized = ImportFile(fileName: file.fileName, data: Data(pdf.csvText.utf8))
                lines = pdf.lines
                pages = pdf.pages
                inferredDirection = pages.contains { $0.status == .verifiedBalance }
                rows = pdf.rows
            } catch let error as ImportError {
                throw error
            } catch PDFStatementError.noText {
                throw ImportError.unsupportedFormat(
                    reason: String(localized: "Im PDF konnte auch die lokale Texterkennung keine lesbaren Transaktionen finden. Bitte verwende einen schärferen Scan oder einen CSV-Export.")
                )
            } catch PDFStatementError.noTable {
                throw ImportError.unsupportedFormat(
                    reason: String(localized: "Im PDF wurde keine Transaktionstabelle mit Datum und Betrag gefunden.")
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ImportError.unsupportedFormat(
                    reason: String(localized: "Das PDF konnte nicht geöffnet werden (beschädigt oder passwortgeschützt).")
                )
            }
        } else {
            pages = []
            let isSheet = XLSXConverter.isZipArchive(file.data)
            let decoded = isSheet ? try XLSXConverter.csvText(from: file.data, roundsNumbers: roundsSpreadsheetNumbers) : CSVReader.text(from: file.data)
            let isText = (file.fileName as NSString?)?.pathExtension.lowercased() == "txt"
            let plainLines = isText ? decoded.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) : []
            if isText, ImportAccountMatcher.hasSeparateAccounts(plainLines) {
                throw ImportAccountMatcher.multipleAccountsError
            }
            let summary = isText && BalanceStatementText.hasSummary(in: plainLines)
            if isText, let projected = try summary ? BalanceStatementText.project(plainLines) : BookingValueText.project(plainLines) {
                rows = projected.rows
                let statement = ExtractedStatement(rows: rows, lines: plainLines, pages: [])
                normalized = ImportFile(fileName: file.fileName, data: Data(statement.csvText.utf8))
                lines = plainLines
                inferredDirection = summary
                reviewTextLayout = !summary
            } else {
                inferredDirection = false
                normalized = isSheet ? ImportFile(fileName: file.fileName, data: Data(decoded.utf8)) : file
                do {
                    rows = try CSVReader.parseRows(decoded)
                } catch CSVReadError.unterminatedQuote(let record) {
                    if GenericCSVProvider.looksLikeTable(normalized.data) {
                        throw GenericCSVProvider.unterminatedQuoteError(record: record)
                    }
                    rows = []
                } catch CSVReadError.emptyInput {
                    rows = []
                }
                // Eine Beschreibung in einer Datenzeile ist kein Nachweis
                // für den Kontostand. Nur den Vorspann betrachten.
                let first = rows.prefix(30).prefix { row in
                    GenericCSVMapping.detect(in: CSVDocument(headers: row, records: [])) == nil
                }
                lines = first.filter { $0.count <= 3 && $0.first?.contains(where: \.isLetter) == true }
                    .map { $0.joined(separator: " ") }
            }
        }
        try Task.checkCancellation()
        progress(.parsing)
        table = StatementTable.locate(in: rows)
        if let table {
            let shape = table.document.headers.map(CSVDetection.comparisonKey).joined(separator: "\u{1f}")
            let format = String(describing: ImportFileFormat(file)) + "/" + shape
            formatKey = ImportBatch.fileHash(of: Data(format.utf8))
        } else {
            formatKey = nil
        }
    }
}
