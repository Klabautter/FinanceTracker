import CloudKit
import Foundation
import Testing

@testable import FinanceTracker

/// Prio 3 (Konsistenz-Audit, Data): Tag-Löschung in Budgets, Datum der
/// Kontobewegungen, Sync-Löschung der Budget-Historie, unvollständige
/// CloudKit-Datensätze.
@Suite("Prio3 Daten-Konsistenz")
struct Prio3DataTests {
    private func makeStore() throws -> (SwiftDataStore, AppDependencies) {
        let store = try SwiftDataStore(inMemory: true)
        return (store, AppDependencies.make(container: store.container, baseCurrency: .eur))
    }

    // MARK: - 1. Budget-Tags

    @Test("Tag löschen entfernt ihn aus Budget-Scopes, Budgets bleiben wiederherstellbar")
    func deletingTagCleansBudgetScope() async throws {
        let (_, dependencies) = try makeStore()
        let keep = Tag(name: "Urlaub")
        let gone = Tag(name: "Alt")
        try await dependencies.tagRepository.upsert([keep, gone])
        let budget = Budget(name: "Reisen", amount: 300, tagIDs: [keep.id, gone.id], updatedAt: Date(timeIntervalSince1970: 0))
        try await dependencies.budgetRepository.upsert([budget])

        try await dependencies.tagRepository.delete(id: gone.id)

        let stored = try #require(try await dependencies.budgetRepository.budgets().first { $0.id == budget.id })
        #expect(stored.tagIDs == [keep.id])
        #expect(stored.updatedAt > budget.updatedAt)
        let tags = Set(try await dependencies.tagRepository.tags().map(\.id))
        #expect(stored.tagIDs.isSubset(of: tags))
    }

    // MARK: - 6. Datum für Kontostand = Anzeigedatum

    @Test("Kontobewegung nutzt dieselbe Datumsregel wie die Liste (inkl. Valuta)")
    func movementRowDateMatchesDisplayDate() async throws {
        let (_, dependencies) = try makeStore()
        let valueDate = Date(timeIntervalSince1970: 1_780_000_000)
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        let onlyValueDate = Transaction(
            accountID: UUID(),
            source: .openBanking,
            kind: .purchase,
            amount: Money(amount: -10, currency: .eur),
            valueDate: valueDate,
            rawMerchantName: "Shop",
            createdAt: created
        )
        let booked = Transaction(
            accountID: UUID(),
            source: .openBanking,
            kind: .purchase,
            amount: Money(amount: -5, currency: .eur),
            bookedAt: created,
            valueDate: valueDate,
            rawMerchantName: "Shop"
        )
        try await dependencies.transactionRepository.upsert([onlyValueDate, booked])

        let rows = try await dependencies.transactionRepository.accountMovementRows()
        let byAccount = Dictionary(uniqueKeysWithValues: rows.map { ($0.accountID, $0.date) })
        #expect(byAccount[onlyValueDate.accountID] == onlyValueDate.displayDate)
        #expect(byAccount[onlyValueDate.accountID] == valueDate)
        #expect(byAccount[booked.accountID] == booked.displayDate)
    }

    // MARK: - 7. Sync

    @Test("Entfernte Löschung eines Budget-Historieneintrags wird übernommen")
    func remoteDeletionOfAmountHistoryApplies() async throws {
        let (_, dependencies) = try makeStore()
        let budget = Budget(name: "Lebensmittel", amount: 400)
        try await dependencies.budgetRepository.upsert([budget])
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let entry = BudgetAmountHistory(budgetID: budget.id, periodStart: start, amount: 350)
        try await dependencies.budgetRepository.upsertAmountHistory(entry)
        let before = try await dependencies.budgetRepository.amountHistory(budgetID: budget.id)
        let stored = try #require(before.first { $0.periodStart == start })

        let mapper = SyncRecordMapper(dependencies: dependencies)
        try await mapper.applyDeletion(recordID: SyncRecordID(
            entityKind: .budgetAmountHistory,
            entityKey: stored.id.uuidString.lowercased()
        ))

        let after = try await dependencies.budgetRepository.amountHistory(budgetID: budget.id)
        #expect(!after.contains { $0.id == stored.id })
    }

    private func record(name: String) -> CKRecord {
        let zone = CKRecordZone.ID(zoneName: CloudKitSyncTransport.zoneName, ownerName: CKCurrentUserDefaultName)
        let record = CKRecord(
            recordType: CloudKitSyncTransport.recordType,
            recordID: CKRecord.ID(recordName: name, zoneID: zone)
        )
        record["encryptedPayload"] = Data([1, 2, 3]) as CKRecordValue
        return record
    }

    private var attachmentRecordName: String {
        SyncRecordID(entityKind: .attachment, entityKey: UUID().uuidString.lowercased()).recordName
    }

    @Test("Unlesbares Beleg-Asset wird gemeldet statt still zu nil")
    func unreadableAssetIsReported() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ft-prio3-\(UUID().uuidString).enc")
        try Data([9, 9]).write(to: url)
        let record = record(name: attachmentRecordName)
        record["modifiedAt"] = Date() as CKRecordValue
        record["encryptedAsset"] = CKAsset(fileURL: url)

        // Lesbar: Asset-Inhalt kommt an.
        let parsed = try #require(try CloudKitSyncTransport.parseRecord(record))
        #expect(parsed.encryptedAttachmentData == Data([9, 9]))

        // Datei verschwunden: Fehler statt Beleg-Metadaten ohne Datei.
        try FileManager.default.removeItem(at: url)
        #expect(throws: CloudKitSyncTransport.RecordParseError.unreadableAsset) {
            try CloudKitSyncTransport.parseRecord(record)
        }
    }

    @Test("Fehlender Zeitstempel wird nicht zu 1970")
    func missingModifiedAtIsReported() throws {
        let record = record(name: attachmentRecordName)
        // Neuer, nie gespeicherter Datensatz: auch kein modificationDate.
        #expect(record.modificationDate == nil)
        #expect(throws: CloudKitSyncTransport.RecordParseError.missingModifiedAt) {
            try CloudKitSyncTransport.parseRecord(record)
        }

        let stamp = Date(timeIntervalSince1970: 1_780_000_000)
        record["modifiedAt"] = stamp as CKRecordValue
        #expect(try CloudKitSyncTransport.parseRecord(record)?.modifiedAt == stamp)
    }

    @Test("Unvollständige Datensätze erscheinen mit Anzahl in der Fehlermeldung")
    func unreadableRecordsMessage() {
        let message = CloudKitSyncTransport.userFacingErrorMessage(
            for: CloudKitSyncTransportError.unreadableRecords(count: 3)
        )
        #expect(message.contains("3"))
        #expect(message == CloudKitSyncTransportError.unreadableRecords(count: 3).errorDescription)
    }
}
