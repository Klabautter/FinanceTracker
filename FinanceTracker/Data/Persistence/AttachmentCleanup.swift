import Foundation
import os

/// Hält Belegdateien und ihre Zeilen beim Anlegen, Löschen und Zurückholen
/// zusammen. Files stay recoverable until the owning database mutation has committed.
enum AttachmentCleanup {
    typealias Dependencies = any HasTransactionAttachmentRepository

    private struct Move: Sendable {
        let original: URL
        let quarantined: URL
    }

    private struct Quarantine: Sendable {
        let directory: URL
        let moves: [Move]

        /// Try every restoration even if an individual move fails. Never erase
        /// a nonempty quarantine after a failed restore (manual recovery remains possible).
        func restore() {
            let files = FileManager.default
            for move in moves.reversed() {
                do {
                    try files.createDirectory(at: move.original.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try files.moveItem(at: move.quarantined, to: move.original)
                } catch {
                    Logger(subsystem: "de.klabautter.FinanceTracker", category: "attachment-cleanup")
                        .error("Attachment restoration failed; retained quarantine for recovery")
                }
            }
            if (try? files.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? files.removeItem(at: directory)
            }
        }
    }

    private static func stage(_ attachments: [TransactionAttachment], base: URL) throws -> Quarantine {
        let files = FileManager.default
        let directory = base.appendingPathComponent(".quarantine-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var moves: [Move] = []
        do {
            for attachment in attachments {
                let original = base.appendingPathComponent(attachment.localRelativePath).standardizedFileURL
                // A corrupt metadata path must never move files outside the attachment root.
                guard original.path.hasPrefix(base.standardizedFileURL.path + "/") else {
                    throw CocoaError(.fileReadInvalidFileName)
                }
                guard files.fileExists(atPath: original.path) else { continue }
                let destination = directory.appendingPathComponent(UUID().uuidString)
                try files.moveItem(at: original, to: destination)
                moves.append(Move(original: original, quarantined: destination))
            }
            return Quarantine(directory: directory, moves: moves)
        } catch {
            Quarantine(directory: directory, moves: moves).restore()
            throw error
        }
    }

    /// Löscht Buchungen samt ihren Belegdateien; `perform` entfernt dabei auch
    /// die Zeilen der Belege (`deleteTransactionDependents`).
    /// - Returns: Anzahl der entfernten Belege.
    @discardableResult
    static func withAttachmentCleanup(
        of transactionIDs: Set<UUID>,
        dependencies: Dependencies,
        baseDirectory: URL? = nil,
        isolation: isolated (any Actor)? = #isolation,
        perform: () async throws -> Void
    ) async throws -> Int {
        let repository = dependencies.transactionAttachmentRepository
        let attachments: [TransactionAttachment]
        if transactionIDs.count == 1, let id = transactionIDs.first {
            attachments = try await repository.attachments(transactionID: id)
        } else if transactionIDs.isEmpty {
            attachments = []
        } else {
            attachments = try await repository.allAttachments().filter { transactionIDs.contains($0.transactionID) }
        }
        try await removingFiles(of: attachments, baseDirectory: baseDirectory ?? dependencies.attachmentsDirectory, perform: perform)
        return attachments.count
    }

    /// Löscht ein Konto mit seinen Buchungen und deren Belegen.
    static func deleteAccountWithTransactions(
        id: Account.ID,
        dependencies: any HasAccountRepository & HasTransactionAttachmentRepository & HasTransactionRepository,
        baseDirectory: URL? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let transactionIDs = Set(
            try await dependencies.transactionRepository
                .transactions(matching: TransactionQuery(accountIDs: [id]))
                .map(\.id)
        )
        try await withAttachmentCleanup(of: transactionIDs, dependencies: dependencies, baseDirectory: baseDirectory) {
            try await dependencies.accountRepository.deleteAccountWithTransactions(id: id)
        }
    }

    /// Entfernt die Dateien zusammen mit den Zeilen, die `perform` löscht.
    /// Wirft `perform`, liegen alle Dateien wieder an ihrem Platz. Datei-I/O
    /// läuft nie auf dem Actor des Aufrufers.
    static func removingFiles(
        of attachments: [TransactionAttachment],
        baseDirectory: URL?,
        isolation: isolated (any Actor)? = #isolation,
        perform: () async throws -> Void
    ) async throws {
        guard !attachments.isEmpty else {
            try await perform()
            return
        }
        guard let base = baseDirectory else {
            throw AttachmentService.AttachmentServiceError.applicationSupportUnavailable
        }
        let quarantine = try await Task.detached(priority: .userInitiated) {
            try stage(attachments, base: base)
        }.value
        do {
            try await perform()
        } catch {
            await Task.detached(priority: .userInitiated) { quarantine.restore() }.value
            throw error
        }
        await Task.detached(priority: .utility) {
            // Post-commit temporary-file cleanup is best effort; never rollback DB success.
            try? FileManager.default.removeItem(at: quarantine.directory)
        }.value
    }

    /// Trägt eine frisch abgelegte Datei ein. Wirft `perform`, bleibt auch
    /// keine Datei ohne Eintrag zurück.
    static func keepingFile(
        at relativePath: String,
        in service: AttachmentService,
        isolation: isolated (any Actor)? = #isolation,
        perform: () async throws -> Void
    ) async throws {
        do {
            try await perform()
        } catch {
            await Task.detached(priority: .utility) {
                try? service.delete(relativePath: relativePath)
            }.value
            throw error
        }
    }
}
