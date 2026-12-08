import Foundation
import os

/// Files stay recoverable until the owning database mutation has committed.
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

    /// Only the database closure is rollback-capable. After it commits, metadata
    /// cleanup errors retain quarantine files rather than falsely restoring files
    /// for transactions that no longer exist. File IO never runs on MainActor.
    @MainActor
    @discardableResult
    static func withAttachmentCleanup(
        of transactionIDs: Set<UUID>,
        dependencies: Dependencies,
        baseDirectory: URL? = nil,
        perform: () async throws -> Void
    ) async throws -> Int {
        guard !transactionIDs.isEmpty else {
            try await perform()
            return 0
        }
        let attachments = try await dependencies.transactionAttachmentRepository.allAttachments()
            .filter { transactionIDs.contains($0.transactionID) }
        guard !attachments.isEmpty else {
            try await perform()
            return 0
        }
        let base = try baseDirectory ?? AttachmentService.defaultBaseDirectory()
        let quarantine = try await Task.detached(priority: .userInitiated) {
            try stage(attachments, base: base)
        }.value
        do {
            try await perform()
        } catch {
            await Task.detached(priority: .userInitiated) { quarantine.restore() }.value
            throw error
        }
        for attachment in attachments {
            try await dependencies.transactionAttachmentRepository.delete(id: attachment.id)
        }
        await Task.detached(priority: .utility) {
            // Post-commit temporary-file cleanup is best effort; never rollback DB success.
            try? FileManager.default.removeItem(at: quarantine.directory)
        }.value
        return attachments.count
    }

    /// Compatibility for the transaction bulk-action caller (no enclosing DB mutation).
    @MainActor
    @discardableResult
    static func removeAttachments(
        of transactionIDs: Set<UUID>,
        dependencies: Dependencies,
        baseDirectory: URL? = nil
    ) async throws -> Int {
        try await withAttachmentCleanup(of: transactionIDs, dependencies: dependencies, baseDirectory: baseDirectory) {}
    }
}
