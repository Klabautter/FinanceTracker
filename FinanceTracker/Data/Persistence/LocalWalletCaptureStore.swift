import Foundation

/// Protokoll und Kartenzuordnung als kleine JSON-Datei neben der Datenbank.
/// Bewusst nicht in SwiftData: Beides gilt nur für dieses Gerät und gehört
/// weder in den Sync noch in Backups. Ohne `fileURL` nur im Speicher (Tests).
actor LocalWalletCaptureStore: WalletCaptureStore {
    static let maxEntries = 200

    private struct Contents: Codable {
        var version = 1
        var entries: [WalletCaptureEntry] = []
        var links: [WalletCardLink] = []
    }

    private let fileURL: URL?
    private var cached: Contents?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    static func defaultFileURL() -> URL? {
        AppDataDirectory.root()?.appendingPathComponent("WalletCaptures.json")
    }

    func entries() throws -> [WalletCaptureEntry] {
        try load().entries.sorted { $0.receivedAt > $1.receivedAt }
    }

    func save(_ entry: WalletCaptureEntry) throws {
        var contents = try load()
        if let index = contents.entries.firstIndex(where: { $0.id == entry.id }) {
            contents.entries[index] = entry
        } else {
            contents.entries.append(entry)
            contents.entries.removeFirst(max(0, contents.entries.count - Self.maxEntries))
        }
        try write(contents)
    }

    func links() throws -> [WalletCardLink] {
        try load().links
    }

    func setLink(cardTitle: String, accountID: UUID?) throws {
        var contents = try load()
        let key = WalletCardLink.key(cardTitle)
        contents.links.removeAll { WalletCardLink.key($0.cardTitle) == key }
        if let accountID {
            contents.links.append(WalletCardLink(cardTitle: cardTitle, accountID: accountID))
        }
        try write(contents)
    }

    func clearEntries() throws {
        var contents = try load()
        contents.entries = []
        try write(contents)
    }

    /// Löscht auch eine unlesbare Datei.
    func deleteAll() throws {
        if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        cached = nil
    }

    /// Eine unlesbare Datei wirft, statt still als leer zu gelten (AGENTS #23).
    private func load() throws -> Contents {
        if let cached { return cached }
        var contents = Contents()
        if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: fileURL))
        }
        cached = contents
        return contents
    }

    private func write(_ contents: Contents) throws {
        if let fileURL {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(contents).write(to: fileURL, options: .atomic)
        }
        cached = contents
    }
}
