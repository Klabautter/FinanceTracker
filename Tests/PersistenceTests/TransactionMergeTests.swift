import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

/// Zusammenführen und Löschen betreffen mehrere Tabellen. Sie gelingen ganz
/// oder ändern nichts.
@Suite("TransactionMerge")
struct TransactionMergeTests {
    private func transaction(_ externalID: String) -> Transaction {
        Transaction(
            accountID: UUID(), source: .openBanking, externalID: externalID,
            amount: Money(amount: -10, currency: .eur), bookedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
    }

    @Test("Ein unlesbarer Wert bricht das Zusammenführen ab, ohne etwas zu verändern; danach gelingt es")
    func mergeIsAllOrNothing() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let kept = transaction("a")
        let removed = transaction("b")
        try await dependencies.transactionRepository.upsert([kept, removed])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: removed.id, note: "Notiz", manualKindOverride: .transfer)
        ])
        let commitment = RecurringCommitment(name: "Abo", expectedAmount: 10)
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        try await dependencies.recurringCommitmentRepository.addOccurrence(
            RecurringOccurrence(commitmentID: commitment.id, transactionID: removed.id)
        )
        func setKindOverride(_ raw: String) throws {
            let context = ModelContext(store.container)
            let row = try #require(context.fetch(FetchDescriptor<SDTransactionAnnotationEntity>()).first)
            row.manualKindOverrideRaw = raw
            try context.save()
        }
        var renamed = kept
        renamed.merchantDisplayName = "Neu"

        try setKindOverride("corrupt")
        await #expect(throws: PersistenceDecodingError.self) {
            try await dependencies.transactionRepository.mergeTransactions(into: [renamed], removing: [removed.id: kept.id])
        }
        #expect(try await dependencies.transactionRepository.count() == 2)
        #expect(try await dependencies.transactionRepository.transaction(id: kept.id)?.merchantDisplayName == nil)
        #expect(try await dependencies.recurringCommitmentRepository.allOccurrences().map(\.transactionID) == [removed.id])

        try setKindOverride(TransactionKind.transfer.rawValue)
        // Frische Kontexte: Der Wert wurde an ihnen vorbei repariert.
        let reopened = AppDependencies.make(container: store.container, baseCurrency: .eur)
        try await reopened.transactionRepository.mergeTransactions(into: [renamed], removing: [removed.id: kept.id])
        #expect(try await reopened.transactionRepository.transactions(matching: TransactionQuery()).map(\.id) == [kept.id])
        #expect(try await reopened.recurringCommitmentRepository.allOccurrences().map(\.transactionID) == [kept.id])
        let annotation = try await reopened.transactionAnnotationRepository.annotation(transactionID: kept.id)
        #expect(annotation?.note == "Notiz")
        #expect(annotation?.manualKindOverride == .transfer)
        #expect(try await reopened.transactionRepository.purgeOrphanedDependents() == 0)
    }

    @Test("Ohne Zielbuchung wird nichts gelöscht")
    func mergeNeedsTheKeptTransaction() async throws {
        let dependencies = try AppDependencies.inMemory()
        let kept = transaction("a")
        let removed = transaction("b")
        try await dependencies.transactionRepository.upsert([kept, removed])
        await #expect(throws: TransactionMergeError.missingKeptTransaction) {
            try await dependencies.transactionRepository.mergeTransactions(into: [kept], removing: [removed.id: UUID()])
        }
        #expect(try await dependencies.transactionRepository.count() == 2)
    }

    @Test("Dieselbe Zuordnung zweimal ergibt eine, auf beiden Geräten dieselbe")
    func occurrencesConverge() async throws {
        let commitmentID = UUID()
        let transactionID = UUID()
        let first = RecurringOccurrence(commitmentID: commitmentID, transactionID: transactionID)
        let second = RecurringOccurrence(commitmentID: commitmentID, transactionID: transactionID)
        var survivors: [UUID] = []
        for order in [[first, second], [second, first], [first, second, first]] {
            let repository = try AppDependencies.inMemory().recurringCommitmentRepository
            for occurrence in order { try await repository.addOccurrence(occurrence) }
            let stored = try await repository.allOccurrences()
            #expect(stored.count == 1)
            survivors += stored.map(\.id)
        }
        #expect(Set(survivors).count == 1)
    }

    @Test("Alle Daten löschen leert die Datenbank und die Belegdateien; scheitert es an den Dateien, bleibt alles")
    func wipeKeepsRowsAndFilesTogether() async throws {
        let (store, dependencies) = try AppDependencies.inMemoryWithStore()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("Wipe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let txn = transaction("a")
        try await dependencies.transactionRepository.upsert([txn])
        let service = AttachmentService(attachmentsBaseDirectory: base)
        let stored = try service.store(
            data: Data("beleg".utf8), fileName: "b.pdf", mimeType: "application/pdf", transactionID: txn.id
        )
        try await dependencies.transactionAttachmentRepository.add(TransactionAttachment(
            id: stored.attachmentID, transactionID: txn.id, fileName: "b.pdf",
            mimeType: "application/pdf", localRelativePath: stored.relativePath
        ))
        // Ein Pfad außerhalb des Belegordners wird nie angefasst.
        let context = ModelContext(store.container)
        let row = try #require(context.fetch(FetchDescriptor<SDTransactionAttachmentEntity>()).first)
        row.localRelativePath = "../fremd.pdf"
        try context.save()
        await #expect(throws: (any Error).self) {
            try await LocalDataResetService(dependencies: dependencies).wipe(attachmentsDirectory: base)
        }
        #expect(try await dependencies.transactionRepository.count() == 1)
        #expect(try service.data(forRelativePath: stored.relativePath) == Data("beleg".utf8))

        row.localRelativePath = stored.relativePath
        try context.save()
        let reopened = AppDependencies.make(container: store.container, baseCurrency: .eur)
        try await LocalDataResetService(dependencies: reopened).wipe(attachmentsDirectory: base)
        #expect(try await reopened.transactionRepository.count() == 0)
        #expect(try await reopened.transactionAttachmentRepository.allAttachments().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: service.absoluteURL(forRelativePath: stored.relativePath).path))
    }
}
