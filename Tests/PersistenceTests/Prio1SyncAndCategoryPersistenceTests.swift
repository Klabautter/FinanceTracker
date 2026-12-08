import Foundation
import Testing
@testable import FinanceTracker

@MainActor
struct Prio1SyncAndCategoryPersistenceTests {
    @Test func categoryDeletionGuardsApplyAtBothLayers() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur)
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
        let store = try SwiftDataStore(inMemory: true)
        let deps = AppDependencies.make(container: store.container, baseCurrency: .eur)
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
