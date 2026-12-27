import Foundation
@preconcurrency import SwiftData

extension PersistenceModelActor {
    func loadTransactionBundle(ids: Set<UUID>) throws -> TransactionBundle {
        guard !ids.isEmpty else {
            return TransactionBundle(
                transactions: [], annotations: [], splitLines: [], shares: [], collectionOverrides: [], occurrences: []
            )
        }
        return TransactionBundle(
            transactions: try modelContext.fetch(FetchDescriptor<SDTransactionEntity>(
                predicate: #Predicate { ids.contains($0.id) }
            )).map { try $0.toDomain() },
            annotations: try loadTransactionAnnotations(transactionIDs: ids),
            splitLines: try loadSplitLines(parentTransactionIDs: ids),
            shares: try modelContext.fetch(FetchDescriptor<SDSharedExpenseShareEntity>(
                predicate: #Predicate { ids.contains($0.transactionID) }
            )).map { try $0.toDomain() },
            collectionOverrides: try modelContext.fetch(FetchDescriptor<SDTransactionCollectionOverrideEntity>(
                predicate: #Predicate { ids.contains($0.transactionID) }
            )).map { try $0.toDomain() },
            occurrences: try modelContext.fetch(FetchDescriptor<SDRecurringOccurrenceEntity>(
                predicate: #Predicate { ids.contains($0.transactionID) }
            )).map {
                RecurringOccurrence(
                    id: $0.id, commitmentID: $0.commitmentID, transactionID: $0.transactionID, createdAt: $0.createdAt
                )
            }
        )
    }

    /// Legt gelöschte Buchungen wieder an. Buchungen, die es inzwischen
    /// wieder gibt (etwa über iCloud), bleiben, wie sie sind. Was zu einem
    /// inzwischen gelöschten Konto, Zahlungsplan oder einer gelöschten
    /// Sammlung gehört, bleibt weg, ebenso Verweise auf gelöschte
    /// Kategorien, Tags, Händler und Importe. Liefert die Buchungen, die es jetzt gibt.
    func restoreTransactions(from bundle: TransactionBundle) throws -> Set<UUID> {
        let ids = Set(bundle.transactions.map(\.id))
        let accountIDs = Set(try modelContext.fetch(FetchDescriptor<SDAccountEntity>()).map(\.id))
        let restorable = Set(bundle.transactions.filter { accountIDs.contains($0.accountID) }.map(\.id))
        try saveAtomically {
            let present = Set(try modelContext.fetch(FetchDescriptor<SDTransactionEntity>(
                predicate: #Predicate { ids.contains($0.id) }
            )).map(\.id))
            let missing = restorable.subtracting(present)
            let collectionIDs = Set(try modelContext.fetch(FetchDescriptor<SDTransactionCollectionEntity>()).map(\.id))
            let commitmentIDs = Set(try modelContext.fetch(FetchDescriptor<SDRecurringCommitmentEntity>()).map(\.id))

            let categoryIDs = Set(try modelContext.fetch(FetchDescriptor<SDCategoryEntity>()).map(\.id))
            let tagIDs = Set(try modelContext.fetch(FetchDescriptor<SDTagEntity>()).map(\.id))
            let merchantIDs = Set(try modelContext.fetch(FetchDescriptor<SDMerchantEntity>()).map(\.id))
            let batchIDs = Set(try modelContext.fetch(FetchDescriptor<SDImportBatchEntity>()).map(\.id))

            try stageTransactions(
                bundle.transactions.filter { missing.contains($0.id) }.map { transaction in
                    var restored = transaction
                    restored.categoryID = transaction.categoryID.flatMap { categoryIDs.contains($0) ? $0 : nil }
                    restored.merchantID = transaction.merchantID.flatMap { merchantIDs.contains($0) ? $0 : nil }
                    restored.importBatchID = transaction.importBatchID.flatMap { batchIDs.contains($0) ? $0 : nil }
                    restored.tagIDs = transaction.tagIDs?.filter(tagIDs.contains)
                    return restored
                },
                annotations: bundle.annotations.filter { missing.contains($0.transactionID) }.map { annotation in
                    var restored = annotation
                    restored.tagIDs = annotation.tagIDs?.filter(tagIDs.contains)
                    return restored
                }
            )
            for var line in bundle.splitLines where missing.contains(line.parentTransactionID) {
                line.categoryID = line.categoryID.flatMap { categoryIDs.contains($0) ? $0 : nil }
                modelContext.insert(SDTransactionSplitLineEntity(from: line))
            }
            for share in bundle.shares where missing.contains(share.transactionID) {
                modelContext.insert(SDSharedExpenseShareEntity(from: share))
            }
            for override in bundle.collectionOverrides
            where missing.contains(override.transactionID) && collectionIDs.contains(override.collectionID) {
                modelContext.insert(SDTransactionCollectionOverrideEntity(from: override))
            }
            for occurrence in bundle.occurrences
            where missing.contains(occurrence.transactionID) && commitmentIDs.contains(occurrence.commitmentID) {
                modelContext.insert(SDRecurringOccurrenceEntity(
                    id: occurrence.id,
                    commitmentID: occurrence.commitmentID,
                    transactionID: occurrence.transactionID,
                    createdAt: occurrence.createdAt
                ))
            }
        }
        return restorable
    }
}
