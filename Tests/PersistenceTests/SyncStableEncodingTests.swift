import Foundation
import Testing

@testable import FinanceTracker

/// iCloud-Sync lädt einen Datensatz hoch, sobald sich sein kodierter Inhalt
/// ändert. Unveränderte Daten müssen deshalb bei jedem Lesen gleich kodiert
/// werden. Gefunden am 08.12.2026: Jede Bankverbindung bekam beim Lesen
/// eine neue Zufalls-`userID` und ging bei jedem Abgleich erneut hoch.
@MainActor
@Suite("Sync: stabile Kodierung")
struct SyncStableEncodingTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Unveränderte Daten ergeben bei jedem Lesen denselben Sync-Prüfwert")
    func snapshotHashesAreStable() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let other = Account(name: "Karte", type: .creditCard, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([account, other])
        try await dependencies.connectionRepository.upsert([
            Connection(
                id: UUID(), userID: UUID(), provider: .enablebanking, providerConnectionID: "session",
                institutionID: "bank", status: .active, consentExpiresAt: Date(timeIntervalSince1970: 1_900_000_000),
                lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_800_000_000),
                createdAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                institutionName: "Bank"
            )
        ])
        try await dependencies.budgetRepository.upsert([
            Budget(name: "Alltag", amount: 500, categoryIDs: Set((0..<12).map { _ in UUID() }), accountIDs: [account.id, other.id])
        ])
        try await dependencies.transactionCollectionRepository.upsert([
            try TransactionCollection(
                name: "Reise", systemIconName: "airplane",
                startDate: Date(timeIntervalSince1970: 1_700_000_000), endDateExclusive: Date(timeIntervalSince1970: 1_700_864_000),
                accountIDs: [account.id, other.id]
            )
        ])

        let mapper = SyncRecordMapper(dependencies: dependencies)
        let first = try await mapper.captureLocalSnapshot(fallbackTimestamps: [:])
        let second = try await mapper.captureLocalSnapshot(fallbackTimestamps: [:])

        #expect(first.keys.contains { $0.entityKind == .connection })
        #expect(first.keys.contains { $0.entityKind == .budget })
        #expect(first.keys.contains { $0.entityKind == .transactionCollection })
        let changed = first.filter { second[$0.key]?.contentHash != $0.value.contentHash }
        #expect(changed.isEmpty, "Geändert ohne Änderung: \(changed.keys.map(\.entityKind))")
    }

    @Test("Mengen werden unabhängig von der Einfügereihenfolge gleich kodiert")
    func setsEncodeInFixedOrder() throws {
        let ids = (0..<20).map { _ in UUID() }
        let id = UUID()
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let tags = Array(ids.prefix(3))
        let accounts = Array(ids.suffix(4))
        func set(_ order: [UUID]) -> Set<UUID> {
            var result = Set<UUID>(minimumCapacity: order.count * 4)
            for element in order { result.insert(element) }
            return result
        }
        var forwardBudget = Budget(id: id, name: "B", amount: 1, categoryIDs: set(ids), tagIDs: set(tags), accountIDs: set(accounts), createdAt: created)
        forwardBudget.updatedAt = created
        var backwardBudget = Budget(id: id, name: "B", amount: 1, categoryIDs: set(ids.reversed()), tagIDs: set(tags.reversed()), accountIDs: set(accounts.reversed()), createdAt: created)
        backwardBudget.updatedAt = created
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let forward = try encoder.encode(forwardBudget)
        let backward = try encoder.encode(backwardBudget)
        #expect(forward == backward)
        // Rundreise: Inhalt bleibt erhalten.
        let decoded = try JSONDecoder().decode(Budget.self, from: forward)
        #expect(decoded == forwardBudget)

        let collection = try TransactionCollection(
            name: "S", systemIconName: "tram", startDate: created,
            endDateExclusive: created.addingTimeInterval(86_400), accountIDs: Set(ids), createdAt: created, updatedAt: created
        )
        let reversed = try TransactionCollection(
            id: collection.id, name: "S", systemIconName: "tram", startDate: created,
            endDateExclusive: created.addingTimeInterval(86_400), accountIDs: Set(ids.reversed()), createdAt: created, updatedAt: created
        )
        #expect(try encoder.encode(collection) == encoder.encode(reversed))
        #expect(try JSONDecoder().decode(TransactionCollection.self, from: encoder.encode(collection)) == collection)
    }
}
