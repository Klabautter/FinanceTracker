import Foundation
import SwiftData
import Testing
@testable import FinanceTracker

@MainActor
struct Prio1SyncAndCategoryPersistenceTests {
    @Test func categoryDeletionGuardsApplyAtBothLayers() async throws {
        let deps = try AppDependencies.inMemory()
        let parent = Category(name: "Parent", systemIconName: "tag")
        let child = Category(name: "Child", systemIconName: "tag", parentID: parent.id)
        let leaf = Category(name: "Leaf", systemIconName: "tag")
        try await deps.categoryRepository.upsert([parent, child, leaf])
        let delete = DeleteCategory(categoryRepository: deps.categoryRepository, budgetRepository: deps.budgetRepository)
        await #expect(throws: DeleteCategoryError.hasChildren) { try await delete(parent.id, reassignTo: nil) }
        await #expect(throws: DeleteCategoryError.hasChildren) {
            try await deps.categoryRepository.delete(id: parent.id, reassignTo: leaf.id)
        }
        for target in [parent.id, leaf.id] {
            await #expect(throws: DeleteCategoryError.invalidReassignmentTarget) { try await delete(leaf.id, reassignTo: target) }
            await #expect(throws: DeleteCategoryError.invalidReassignmentTarget) {
                try await deps.categoryRepository.delete(id: leaf.id, reassignTo: target)
            }
        }
        #expect(try await deps.categoryRepository.categories().count == 3)
        try await delete(child.id, reassignTo: leaf.id)
        #expect(try await deps.categoryRepository.category(id: child.id) == nil)
    }

    /// Englische Anzeigenamen der Standardkategorien aus dem Katalog der App.
    private func shippedEnglishNames() throws -> [UUID: String] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FinanceTracker/Resources/Localizable.xcstrings")
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        return try Dictionary(uniqueKeysWithValues: Category.defaultCatalog().map { category in
            let localizations = try #require(strings[category.storedName]?["localizations"] as? [String: [String: Any]])
            let unit = try #require(localizations["en"]?["stringUnit"] as? [String: Any])
            return (category.id, try #require(unit["value"] as? String))
        })
    }

    @Test func englishDefaultNamesAreStoredSyncedAndBackedUpInGerman() async throws {
        let (store, deps) = try AppDependencies.inMemoryWithStore()
        let english = try shippedEnglishNames()
        for category in Category.defaultCatalog() {
            let name = try #require(english[category.id])
            // So legt ein englisches Gerät die Kategorie nach einer Bearbeitung ab.
            var edited = category
            edited.name = name
            try await deps.categoryRepository.upsert([edited])
            #expect(edited.storedName == category.storedName)

            // Sync und Backup einer älteren Version bringen den englischen Namen mit.
            var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(category)) as? [String: Any])
            #expect(object["name"] as? String == category.storedName)
            object["name"] = name
            let decoded = try JSONDecoder().decode(FinanceTracker.Category.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(decoded == category)
        }
        let stored = try ModelContext(store.container).fetch(FetchDescriptor<SDCategoryEntity>())
        #expect(Set(stored.map(\.name)) == Set(Category.defaultCatalog().map(\.storedName)))
    }

    @Test func overwrittenDefaultNameIsReadBackAndCustomNamesStay() async throws {
        let (store, deps) = try AppDependencies.inMemoryWithStore()
        let custom = Category(name: "Groceries", systemIconName: "cart")
        var renamed = Category.rent
        renamed.name = "Kaltmiete"
        try await deps.categoryRepository.upsert([Category.groceries, custom, renamed])
        let context = ModelContext(store.container)
        let groceriesID = Category.groceries.id
        let row = try #require(context.fetch(FetchDescriptor<SDCategoryEntity>()).first { $0.id == groceriesID })
        row.name = "Groceries"
        try context.save()

        #expect(try await deps.categoryRepository.category(id: groceriesID) == Category.groceries)
        #expect(try await deps.categoryRepository.category(id: custom.id)?.storedName == "Groceries")
        #expect(try await deps.categoryRepository.category(id: renamed.id)?.name == "Kaltmiete")
    }

    @Test func commitmentKeepsItsOwnTimestamp() async throws {
        let deps = try AppDependencies.inMemory()
        let changed = Date(timeIntervalSince1970: 1_700_000_000)
        var commitment = RecurringCommitment(name: "Abo", expectedAmount: 10, createdAt: changed, updatedAt: changed)
        try await deps.recurringCommitmentRepository.upsert([commitment])
        // Ein eingespielter Stand vom anderen Gerät ist hier keine neue Änderung.
        commitment.name = "Streaming"
        commitment.updatedAt = changed.addingTimeInterval(60)
        try await deps.recurringCommitmentRepository.upsert([commitment])
        #expect(try await deps.recurringCommitmentRepository.commitments() == [commitment])
    }

    @Test func deletingAnIncomeResetsItsBudgetsAndKeepsTheBackupRestorable() async throws {
        let deps = try AppDependencies.inMemory()
        let salary = RecurringCommitment(name: "Gehalt", direction: .income, expectedAmount: 2_000)
        try await deps.recurringCommitmentRepository.upsert([salary])
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let bound = Budget(name: "Essen", amount: 300, periodPolicy: .salaryCycle(recurringIncomeID: salary.id), updatedAt: old)
        let other = Budget(name: "Reisen", amount: 100, periodPolicy: .calendarMonth(startDay: 15), updatedAt: old)
        try await deps.budgetRepository.upsert([bound, other])

        try await deps.recurringCommitmentRepository.delete(id: salary.id)

        let budgets = try await deps.budgetRepository.budgets()
        let reset = try #require(budgets.first { $0.id == bound.id })
        #expect(reset.periodPolicy == .calendarMonth(startDay: 1))
        #expect(reset.updatedAt > old)
        #expect(budgets.first { $0.id == other.id }?.periodPolicy == .calendarMonth(startDay: 15))
        try BackupRestoreService.validate(await BackupService.makeBackup(dependencies: deps))
    }

    @Test func budgetTimestampRoundTripsAndDecodesLegacyArchives() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let budget = Budget(name: "Budget", amount: 100, createdAt: date, updatedAt: date.addingTimeInterval(10))
        let data = try JSONEncoder().encode(budget)
        #expect(try JSONDecoder().decode(Budget.self, from: data) == budget)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "updatedAt")
        let legacy = try JSONDecoder().decode(Budget.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.updatedAt == date)
        object.removeValue(forKey: "createdAt")
        let oldest = try JSONDecoder().decode(Budget.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(oldest.createdAt == nil)
        #expect(oldest.updatedAt == Date(timeIntervalSince1970: 0))
        #expect(try SDBudget2Entity(from: budget).toDomain().updatedAt == budget.updatedAt)
    }

    @Test func localCategoryEditUsesFreshConflictTimestamp() async throws {
        let deps = try AppDependencies.inMemory()
        var category = Category(name: "Before", systemIconName: "tag")
        try await deps.categoryRepository.upsert([category])
        let mapper = SyncRecordMapper(dependencies: deps)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        let now = old.addingTimeInterval(100)
        let id = SyncRecordID(entityKind: .category, entityKey: category.id.uuidString.lowercased())
        let initialSnapshot = try await mapper.captureLocalSnapshot(fallbackTimestamps: [:], now: old)
        let initial = try #require(initialSnapshot[id])
        let hashes = [id.recordName: initial.contentHash]
        let timestamps = [id.recordName: old]
        let unchangedSnapshot = try await mapper.captureLocalSnapshot(fallbackTimestamps: timestamps, syncedHashes: hashes, now: now)
        #expect(unchangedSnapshot[id]?.modifiedAt == old)
        category.name = "After"
        try await deps.categoryRepository.upsert([category])
        let changedSnapshot = try await mapper.captureLocalSnapshot(fallbackTimestamps: timestamps, syncedHashes: hashes, now: now)
        let changed = try #require(changedSnapshot[id])
        #expect(changed.modifiedAt == now)
        let future = now.addingTimeInterval(100)
        let clockSkewSnapshot = try await mapper.captureLocalSnapshot(fallbackTimestamps: [id.recordName: future], syncedHashes: hashes, now: now)
        #expect(clockSkewSnapshot[id]?.modifiedAt == future)
        #expect(!SyncRecordMapper.remoteWins(remoteModifiedAt: old.addingTimeInterval(50), remoteHash: "remote", local: changed, lastSyncedHash: initial.contentHash))
        #expect(SyncRecordMapper.remoteWins(remoteModifiedAt: now.addingTimeInterval(1), remoteHash: "remote", local: changed, lastSyncedHash: initial.contentHash))
    }

    @Test func concurrentRevisionChangeSuppressesRemoteDeletion() {
        let id = SyncRecordID(entityKind: .transaction, entityKey: UUID().uuidString.lowercased())
        #expect(CloudSyncEngine.remoteDeletionCandidates(syncedRecordNames: [id.recordName], snapshotRecordIDs: [], remotelyDeletedIDs: [], revisionBefore: 1, revisionAfter: 2).isEmpty)
        #expect(CloudSyncEngine.remoteDeletionCandidates(syncedRecordNames: [id.recordName], snapshotRecordIDs: [], remotelyDeletedIDs: [], revisionBefore: 2, revisionAfter: 2) == [id])
    }
}
