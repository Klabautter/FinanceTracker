import Foundation
import SwiftUI
import UniformTypeIdentifiers

// `FileDocument`-Wrapper für Export und Backup (Settings → Daten). Sie
// liegen bewusst im Features-Layer: Data liefert nur reine Werte
// (`TransactionsCSVExport`, Backup-`Data`) und importiert kein SwiftUI.
//
// Lesen schlägt bei fehlendem oder unlesbarem Inhalt fehl, statt still ein
// leeres Dokument zu liefern (Regel 17).

/// CSV-Export der Buchungen.
struct TransactionsCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    static var writableContentTypes: [UTType] { [.commaSeparatedText] }

    var csv: String

    init(csv: String) {
        self.csv = csv
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let csv = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.csv = csv
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(csv.utf8))
    }
}

/// Backup als JSON-Datei.
struct BackupJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static func defaultFileName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "FinanceTracker-Backup-\(formatter.string(from: now)).json"
    }
}

/// WP29: `.ftbackup`-Export.
struct BackupPackageDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.init(exportedAs: "de.klabautter.ftbackup")]
    }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
