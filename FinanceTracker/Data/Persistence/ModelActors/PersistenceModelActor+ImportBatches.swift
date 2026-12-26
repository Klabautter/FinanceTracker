import Foundation
@preconcurrency import SwiftData

/// Teil von `PersistenceModelActor` (nach Thema aufgeteilt, Roadmap 7.3).
extension PersistenceModelActor {
    func commitImportBatch(
        batch: ImportBatch,
        inserts: [Transaction],
        updates: [Transaction]
    ) throws {
        do {
            let allByID = (inserts + updates).reduce(into: [UUID: Transaction]()) { result, transaction in
                result[transaction.id] = transaction
            }
            let all = Array(allByID.values)
            if !all.isEmpty {
                let ids = Set(allByID.keys)
                let descriptor = FetchDescriptor<SDTransactionEntity>(
                    predicate: #Predicate { ids.contains($0.id) }
                )
                let existingRows = try modelContext.fetch(descriptor)
                let existingByID = Dictionary(uniqueKeysWithValues: existingRows.map { ($0.id, $0) })

                for transaction in all {
                    if let entity = existingByID[transaction.id] {
                        entity.update(from: transaction)
                    } else {
                        modelContext.insert(SDTransactionEntity(from: transaction))
                    }
                }

                try syncDerivedTransactionIndexes(for: all)
            }

            let batchID = batch.id
            let batchDescriptor = FetchDescriptor<SDImportBatchEntity>(
                predicate: #Predicate { $0.id == batchID }
            )
            if let existingBatch = try modelContext.fetch(batchDescriptor).first {
                existingBatch.update(from: batch)
            } else {
                modelContext.insert(SDImportBatchEntity(from: batch))
            }

            // Transaktionen, Suchindex, Tag-Join-Index und ImportBatch sind
            // eine gemeinsame persistente Commit-Einheit.
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    func rollbackImportBatch(id: UUID) throws {
        do {
            let batchDescriptor = FetchDescriptor<SDImportBatchEntity>(
                predicate: #Predicate { $0.id == id }
            )
            guard let batchEntity = try modelContext.fetch(batchDescriptor).first else { return }

            // Ohne lesbare Mutationen ist unbekannt, was der Import geändert
            // hat. Dann nichts löschen und den Import nicht verwerfen (§17).
            // Altform (Array) und neue Form (mit Zeilengründen) werden
            // gelesen; die Zeilengründe verschwinden mit der Zeile.
            let mutations = try batchEntity.decodedMutations()

            let transactionIDs = Set(mutations.map(\.transactionID))
            let transactionDescriptor = FetchDescriptor<SDTransactionEntity>(
                predicate: #Predicate { transactionIDs.contains($0.id) }
            )
            let rowsByID = Dictionary(
                uniqueKeysWithValues: try modelContext.fetch(transactionDescriptor).map { ($0.id, $0) }
            )
            var insertedIDs = Set<UUID>()
            var restoredTransactions: [Transaction] = []

            for mutation in mutations {
                guard let entity = rowsByID[mutation.transactionID] else { continue }
                switch mutation.kind {
                case .inserted:
                    insertedIDs.insert(mutation.transactionID)
                case .updated:
                    guard let snapshot = mutation.previousSnapshot else { continue }
                    var restored = try snapshot.restoring(id: mutation.transactionID)
                    // Snapshots enthalten nur Importdaten. Die noch auf älteren
                    // Buchungen liegenden Nutzereingaben müssen wie die separat
                    // gespeicherten Annotationen auch nach Rücknahme erhalten bleiben.
                    let current = try entity.toDomain()
                    restored.note = current.note
                    restored.reviewed = current.reviewed
                    restored.excludedFromAnalytics = current.excludedFromAnalytics
                    restored.tagIDs = current.tagIDs
                    entity.update(from: restored)
                    restoredTransactions.append(restored)
                }
            }

            // Eingefügte Buchungen verschwinden samt allem, was daran hängt
            // (Annotationen, Splits, Overrides, Zuordnungen, Belege).
            try deleteTransactionDependents(transactionIDs: insertedIDs)
            // Auch die automatische Gegenbuchung im Bargeldkonto, sonst stünde
            // sie nach einem erneuten Import doppelt dort.
            let mirrorIDs = Set(insertedIDs.map { Optional(MirrorCashWithdrawal.mirrorExternalID(for: $0)) })
            try deleteTransactionRowsWithDependents(modelContext.fetch(FetchDescriptor<SDTransactionEntity>(
                predicate: #Predicate { mirrorIDs.contains($0.externalID) }
            )))
            for id in insertedIDs {
                if let entity = rowsByID[id] { modelContext.delete(entity) }
            }
            try syncDerivedTransactionIndexes(for: restoredTransactions)
            modelContext.delete(batchEntity)
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}
