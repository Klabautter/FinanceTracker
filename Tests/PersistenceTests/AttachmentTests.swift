import Foundation
import Testing

@testable import FinanceTracker

/// Einzelne Schreibzugriffe scheitern, bis der Test sie freigibt.
private actor FailableAttachmentRepository: TransactionAttachmentRepository, HasTransactionAttachmentRepository {
    struct Unavailable: Error {}

    private let base: any TransactionAttachmentRepository
    private var failsWrites = false
    nonisolated var transactionAttachmentRepository: any TransactionAttachmentRepository { self }
    /// Der Test nennt den Ordner selbst.
    nonisolated var attachmentsDirectory: URL? { nil }

    init(base: any TransactionAttachmentRepository) { self.base = base }

    func setFailsWrites(_ fails: Bool) { failsWrites = fails }

    func attachments(transactionID: UUID) async throws -> [TransactionAttachment] {
        try await base.attachments(transactionID: transactionID)
    }
    func allAttachments() async throws -> [TransactionAttachment] { try await base.allAttachments() }
    func add(_ attachment: TransactionAttachment) async throws {
        if failsWrites { throw Unavailable() }
        try await base.add(attachment)
    }
    func delete(id: UUID) async throws {
        if failsWrites { throw Unavailable() }
        try await base.delete(id: id)
    }
}

@MainActor
@Suite("Attachments")
struct AttachmentsTests {
    @Test("Persistenz: Attachments je Transaktion laden/löschen")
    func persistencePerTransaction() async throws {
        let dependencies = try AppDependencies.inMemory()

        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)
        let txn = Transaction(
            id: UUID(),
            accountID: account.id,
            source: .manual,
            externalID: "att-1",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(10), currency: .eur),
            bookedAt: Date(),
            rawDescription: "x",
            rawMerchantName: "X",
            merchantDisplayName: "X"
        )
        try await dependencies.transactionRepository.upsert([txn])

        let a1 = TransactionAttachment(
            transactionID: txn.id,
            fileName: "beleg.pdf",
            mimeType: "application/pdf",
            localRelativePath: "\(txn.id.uuidString)/a.pdf"
        )
        let a2 = TransactionAttachment(
            transactionID: txn.id,
            fileName: "foto.png",
            mimeType: "image/png",
            localRelativePath: "\(txn.id.uuidString)/b.png"
        )
        try await dependencies.transactionAttachmentRepository.add(a1)
        try await dependencies.transactionAttachmentRepository.add(a2)

        let loaded = try await dependencies.transactionAttachmentRepository.attachments(transactionID: txn.id)
        #expect(loaded.count == 2)

        try await dependencies.transactionAttachmentRepository.delete(id: a1.id)
        let afterDelete = try await dependencies.transactionAttachmentRepository.attachments(transactionID: txn.id)
        #expect(afterDelete.count == 1)
        #expect(afterDelete.first?.fileName == "foto.png")
    }

    @Test("Scheitert die Datenbank, bleiben Datei und Eintrag beim Anlegen, Löschen und Rückgängig zusammen")
    func fileAndRowStayTogetherWhenTheDatabaseFails() async throws {
        let repository = FailableAttachmentRepository(base: try AppDependencies.inMemory().transactionAttachmentRepository)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Attachments-\(UUID().uuidString)")
        let base = root.appendingPathComponent("Belege")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Rechnung.pdf")
        try Data("%PDF-1.4 test".utf8).write(to: source)
        func storedFiles() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: base.path).filter { $0.hasSuffix(".pdf") }
        }
        let model = TransactionAttachmentModel(transactionID: UUID(), dependencies: repository, baseDirectory: base)

        await repository.setFailsWrites(true)
        await model.importFile(source)
        #expect(model.actionError != nil)
        #expect(try storedFiles().isEmpty)

        await repository.setFailsWrites(false)
        await model.importFile(source)
        let attachment = try #require(model.attachments.first)
        let files = try storedFiles()
        #expect(files.count == 1)

        await repository.setFailsWrites(true)
        await model.delete(attachment)
        #expect(model.actionError != nil)
        #expect(model.lastRemoved == nil)
        #expect(try storedFiles() == files)
        #expect(try await repository.allAttachments() == [attachment])

        await repository.setFailsWrites(false)
        await model.delete(attachment)
        #expect(try storedFiles().isEmpty)
        await repository.setFailsWrites(true)
        await model.undoDelete()
        #expect(model.actionError != nil)
        #expect(try storedFiles().isEmpty)

        await repository.setFailsWrites(false)
        await model.undoDelete()
        #expect(model.attachments.map(\.id) == [attachment.id])
        #expect(try storedFiles().count == 1)
    }
}
