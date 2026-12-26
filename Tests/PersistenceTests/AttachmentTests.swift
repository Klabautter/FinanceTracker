import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("Attachments")
struct AttachmentsTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Persistenz: Attachments je Transaktion laden/löschen")
    func persistencePerTransaction() async throws {
        let dependencies = try makeDependencies()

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
}
