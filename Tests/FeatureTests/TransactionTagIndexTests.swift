import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@MainActor
@Suite("TransactionTagIndex")
struct TransactionTagIndexTests {

    private func makeDependencies() throws -> (AppDependencies, ModelContainer) {
        let store = try SwiftDataStore(inMemory: true)
        return (AppDependencies.make(container: store.container, baseCurrency: .eur), store.container)
    }

    private func makeTxn(
        accountID: UUID,
        merchant: String,
        tagIDs: [UUID] = [],
        index: Int = 0
    ) -> Transaction {
        Transaction(
            id: UUID(),
            accountID: accountID,
            source: .demo,
            externalID: "tag-\(index)-\(UUID().uuidString)",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -Decimal(index + 1), currency: .eur),
            bookedAt: Date().addingTimeInterval(TimeInterval(-3600 * index)),
            rawDescription: merchant,
            rawMerchantName: merchant,
            merchantDisplayName: merchant,
            tagIDs: tagIDs
        )
    }

    @Test("Write-through: Upsert mit tagIDs erzeugt Join-Rows; Usage-Counts stimmen")
    func writeThroughAndCounts() async throws {
        let (dependencies, _) = try makeDependencies()
        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        let urlaub = UUID()
        let italien = UUID()
        try await dependencies.tagRepository.upsert([
            Tag(id: urlaub, name: "Urlaub 2026", colorToken: .blue),
            Tag(id: italien, name: "Italien", colorToken: .teal)
        ])

        try await dependencies.transactionRepository.upsert([
            makeTxn(accountID: account.id, merchant: "Hotel", tagIDs: [urlaub, italien], index: 0),
            makeTxn(accountID: account.id, merchant: "Strand", tagIDs: [urlaub], index: 1),
            makeTxn(accountID: account.id, merchant: "Office", index: 2)
        ])

        let counts = try await dependencies.tagRepository.usageCounts()
        #expect(counts[urlaub] == 2)
        #expect(counts[italien] == 1)
    }

    @Test("ANY-Tag-Filter findet Treffer weit über die erste Seite hinaus (kein Cap)")
    func filterBeyondFirstPage() async throws {
        let (dependencies, _) = try makeDependencies()
        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        let targetTag = UUID()
        let otherTag = UUID()
        try await dependencies.tagRepository.upsert([
            Tag(id: targetTag, name: "Gesucht", colorToken: .blue),
            Tag(id: otherTag, name: "Anders", colorToken: .teal)
        ])

        // 900 Rows: Nur jede zweite trägt den Gesucht-Tag. Die Treffer liegen
        // über die erste Seite (300) hinaus, der Pushdown liefert sie
        // vollständig, ohne willkürliche Nachlade-Caps.
        var rows: [Transaction] = []
        for index in 0..<900 {
            let tags = index % 2 == 0 ? [targetTag] : [otherTag]
            rows.append(makeTxn(accountID: account.id, merchant: "Händler \(index)", tagIDs: tags, index: index))
        }
        try await dependencies.transactionRepository.upsert(rows)

        var query = TransactionQuery()
        query.tagIDs = [targetTag]
        let page = try await dependencies.transactionRepository.transactionPage(
            matching: query,
            sort: .dateAscending,
            offset: 0,
            limit: 1000
        )
        #expect(page.transactions.count == 450)
        #expect(page.transactions.allSatisfy { ($0.tagIDs ?? []).contains(targetTag) })
        #expect(!page.hasMore)

        // Paginiert: zweite Seite über den gefilterten Treffern.
        let secondPage = try await dependencies.transactionRepository.transactionPage(
            matching: query,
            sort: .dateAscending,
            offset: 400,
            limit: 100
        )
        #expect(secondPage.transactions.count == 50)
        let firstIDs = Set(page.transactions.prefix(400).map(\.id))
        #expect(firstIDs.isDisjoint(with: Set(secondPage.transactions.map(\.id))))
    }

    @Test("Tag-Delete: Join-Rows weg, Transaktionen bleiben, Counts aktualisiert")
    func tagDeleteRemovesLinks() async throws {
        let (dependencies, _) = try makeDependencies()
        try await dependencies.accountRepository.upsert([
            Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        ])
        let account = try #require(await dependencies.accountRepository.accounts().first)

        let doomedTag = UUID()
        try await dependencies.tagRepository.upsert([
            Tag(id: doomedTag, name: "Weg damit", colorToken: .red)
        ])

        let txnA = makeTxn(accountID: account.id, merchant: "A", tagIDs: [doomedTag], index: 0)
        let txnB = makeTxn(accountID: account.id, merchant: "B", tagIDs: [], index: 1)
        try await dependencies.transactionRepository.upsert([txnA, txnB])

        #expect(try await dependencies.tagRepository.usageCounts()[doomedTag] == 1)

        try await dependencies.tagRepository.delete(id: doomedTag)

        // Counts weg, Transaktionen bleiben.
        let counts = try await dependencies.tagRepository.usageCounts()
        #expect(counts[doomedTag] == nil)
        let remaining = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(remaining.count == 2)
    }
}
