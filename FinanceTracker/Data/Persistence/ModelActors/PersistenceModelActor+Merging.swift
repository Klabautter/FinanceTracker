import Foundation
@preconcurrency import SwiftData

extension PersistenceModelActor {
    func mergeTransactions(into kept: [Transaction], removing: [Transaction.ID: Transaction.ID]) throws {
        let keptIDs = Set(kept.map(\.id))
        let removedIDs = Set(removing.keys)
        guard keptIDs.isSuperset(of: removing.values), keptIDs.isDisjoint(with: removedIDs) else {
            throw TransactionMergeError.missingKeptTransaction
        }
        try saveAtomically {
            let removedRows = try modelContext.fetch(FetchDescriptor<SDTransactionEntity>(
                predicate: #Predicate { removedIDs.contains($0.id) }
            ))
            let annotations = try mergedAnnotations(
                kept: kept,
                removed: try removedRows.map { try $0.toDomain() },
                removing: removing
            )
            try deleteRows(#Predicate<SDTransactionAnnotationEntity> { removedIDs.contains($0.transactionID) })

            try moveDependents(
                of: SDTransactionSplitLineEntity.self,
                removing: removing,
                matching: { ids in #Predicate { ids.contains($0.parentTransactionID) } },
                owner: \.parentTransactionID,
                slot: { _ in 0 },
                move: { $0.parentTransactionID = $1 }
            )
            try moveDependents(
                of: SDSharedExpenseShareEntity.self,
                removing: removing,
                matching: { ids in #Predicate { ids.contains($0.transactionID) } },
                owner: \.transactionID,
                slot: { _ in 0 },
                move: { $0.transactionID = $1 }
            )
            try moveDependents(
                of: SDTransactionAttachmentEntity.self,
                removing: removing,
                matching: { ids in #Predicate { ids.contains($0.transactionID) } },
                owner: \.transactionID,
                slot: \.id,
                move: { $0.transactionID = $1 }
            )
            try moveDependents(
                of: SDTransactionCollectionOverrideEntity.self,
                removing: removing,
                matching: { ids in #Predicate { ids.contains($0.transactionID) } },
                owner: \.transactionID,
                slot: \.collectionID,
                move: { row, keptID in
                    row.transactionID = keptID
                    row.compositeKey = TransactionCollectionOverride.compositeKey(
                        collectionID: row.collectionID,
                        transactionID: keptID
                    )
                }
            )
            try moveDependents(
                of: SDRecurringOccurrenceEntity.self,
                removing: removing,
                matching: { ids in #Predicate { ids.contains($0.transactionID) } },
                owner: \.transactionID,
                slot: \.commitmentID,
                move: { $0.transactionID = $1 }
            )

            try stageTransactions(kept, annotations: annotations)
            try deleteDerivedTransactionIndexes(transactionIDs: removedIDs)
            try deleteTransactionRows(removedRows)
        }
    }

    /// Annotationen der behaltenen Buchungen, ergänzt um das, was nur an den
    /// entfernten steht. Unveränderte sind nicht dabei.
    private func mergedAnnotations(
        kept: [Transaction],
        removed: [Transaction],
        removing: [Transaction.ID: Transaction.ID]
    ) throws -> [TransactionAnnotation] {
        let allIDs = Set(kept.map(\.id)).union(removing.keys)
        let storedByID = Dictionary(
            uniqueKeysWithValues: try loadTransactionAnnotations(transactionIDs: allIDs).map { ($0.transactionID, $0) }
        )
        let removedByKept = Dictionary(grouping: removed) { removing[$0.id] }
        return kept.compactMap { transaction in
            let own = storedByID[transaction.id] ?? TransactionAnnotation.legacyFallback(for: transaction)
            var merged = own
            for duplicate in (removedByKept[transaction.id] ?? []).sorted(by: { Self.idPrecedes($0.id, $1.id) }) {
                merged.fillGaps(from: storedByID[duplicate.id] ?? TransactionAnnotation.legacyFallback(for: duplicate))
            }
            guard merged != own else { return nil }
            merged.updatedAt = Date()
            return merged
        }
    }

    /// Hängt die Zeilen der entfernten Buchungen an die behaltenen um. Einen
    /// Platz (`slot`), den die behaltene Buchung schon selbst belegt, behält
    /// sie; die Zeile der entfernten entfällt dann. Speichert NICHT.
    private func moveDependents<Row: PersistentModel, Slot: Hashable>(
        of type: Row.Type,
        removing: [Transaction.ID: Transaction.ID],
        matching: (Set<UUID>) -> Predicate<Row>,
        owner: (Row) -> UUID,
        slot: (Row) -> Slot,
        move: (Row, UUID) -> Void
    ) throws {
        let ids = Set(removing.keys).union(removing.values)
        let rowsByOwner = Dictionary(
            grouping: try modelContext.fetch(FetchDescriptor<Row>(predicate: matching(ids))),
            by: owner
        )
        var takenByKept: [UUID: Set<Slot>] = [:]
        for (removedID, keptID) in removing.sorted(by: { Self.idPrecedes($0.key, $1.key) }) {
            guard let rows = rowsByOwner[removedID] else { continue }
            let taken = takenByKept[keptID] ?? Set((rowsByOwner[keptID] ?? []).map(slot))
            for row in rows {
                if taken.contains(slot(row)) {
                    modelContext.delete(row)
                } else {
                    move(row, keptID)
                }
            }
            takenByKept[keptID] = taken.union(rows.map(slot))
        }
    }
}
