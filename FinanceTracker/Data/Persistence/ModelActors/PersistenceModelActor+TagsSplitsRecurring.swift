import Foundation
@preconcurrency import SwiftData

extension PersistenceModelActor {
    // MARK: - Tag-Relation-Index

    /// Tag-ID-Pushdown mit Match-Modus.
    /// - `.any`: Union der Join-Rows.
    /// - `.all`: Intersection auf ID-Ebene (je Tag die ID-Menge, dann
    ///   Schneiden, vollständige Semantik ohne Seiten-Cap).
    func loadTransactionIDs(tagIDs: Set<UUID>, mode: TagMatchMode) throws -> Set<UUID> {
        guard !tagIDs.isEmpty else { return [] }
        switch mode {
        case .any:
            let descriptor = FetchDescriptor<SDTransactionTagEntity>(
                predicate: #Predicate { tagIDs.contains($0.tagID) }
            )
            return Set(try modelContext.fetch(descriptor).map(\.transactionID))
        case .all:
            var intersection: Set<UUID>? = nil
            for tagID in tagIDs {
                let single = Set([tagID])
                let descriptor = FetchDescriptor<SDTransactionTagEntity>(
                    predicate: #Predicate { single.contains($0.tagID) }
                )
                let ids = Set(try modelContext.fetch(descriptor).map(\.transactionID))
                intersection = intersection.map { $0.intersection(ids) } ?? ids
                if intersection?.isEmpty == true { break }
            }
            return intersection ?? []
        }
    }

    func loadTagUsageCounts() throws -> [UUID: Int] {
        let rows = try modelContext.fetch(FetchDescriptor<SDTransactionTagEntity>())
        var counts: [UUID: Int] = [:]
        for row in rows {
            counts[row.tagID, default: 0] += 1
        }
        return counts
    }

    func loadAllSplitLines() throws -> [TransactionSplitLine] {
        try modelContext.fetch(FetchDescriptor<SDTransactionSplitLineEntity>()).map { try $0.toDomain() }
    }

    func loadSplitLines(parentTransactionID: UUID) throws -> [TransactionSplitLine] {
        let descriptor = FetchDescriptor<SDTransactionSplitLineEntity>(
            predicate: #Predicate { $0.parentTransactionID == parentTransactionID }
        )
        return try modelContext.fetch(descriptor).map { try $0.toDomain() }
    }

    func loadSplitLines(parentTransactionIDs: Set<UUID>) throws -> [TransactionSplitLine] {
        guard !parentTransactionIDs.isEmpty else { return [] }
        let descriptor = FetchDescriptor<SDTransactionSplitLineEntity>(
            predicate: #Predicate { parentTransactionIDs.contains($0.parentTransactionID) }
        )
        return try modelContext.fetch(descriptor).map { try $0.toDomain() }
    }

    func replaceSplitLines(parentTransactionID: UUID, with lines: [TransactionSplitLine]) throws {
        let descriptor = FetchDescriptor<SDTransactionSplitLineEntity>(
            predicate: #Predicate { $0.parentTransactionID == parentTransactionID }
        )
        let existing = try modelContext.fetch(descriptor)
        let targetIDs = Set(lines.map(\.id))
        var existingByID: [UUID: SDTransactionSplitLineEntity] = [:]
        for entity in existing {
            if targetIDs.contains(entity.id) {
                existingByID[entity.id] = entity
            } else {
                modelContext.delete(entity)
            }
        }
        for line in lines {
            if let entity = existingByID[line.id] {
                entity.update(from: line)
            } else {
                modelContext.insert(SDTransactionSplitLineEntity(from: line))
            }
        }
        try modelContext.saveIfNeeded()
    }

    func deleteSplitLines(parentTransactionID: UUID) throws {
        let descriptor = FetchDescriptor<SDTransactionSplitLineEntity>(
            predicate: #Predicate { $0.parentTransactionID == parentTransactionID }
        )
        for entity in try modelContext.fetch(descriptor) {
            modelContext.delete(entity)
        }
        try modelContext.saveIfNeeded()
    }

    func loadRecurringCommitments() throws -> [RecurringCommitment] {
        try modelContext.fetch(FetchDescriptor<SDRecurringCommitmentEntity>()).map { try $0.toDomain() }
    }

    func upsertRecurringCommitments(_ commitments: [RecurringCommitment]) throws {
        let ids = Set(commitments.map(\.id))
        let descriptor = FetchDescriptor<SDRecurringCommitmentEntity>(
            predicate: #Predicate { ids.contains($0.id) }
        )
        let existingByID = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(descriptor).map { ($0.id, $0) }
        )
        for commitment in commitments {
            if let entity = existingByID[commitment.id] {
                entity.update(from: commitment)
            } else {
                modelContext.insert(SDRecurringCommitmentEntity(from: commitment))
            }
        }
        try modelContext.saveIfNeeded()
    }

    /// Löscht einen Zahlungsplan mit seinen Zuordnungen. Budgets, die von
    /// diesem Gehalt zum nächsten liefen, laufen danach im Kalendermonat.
    func deleteRecurringCommitment(id: UUID) throws {
        try saveAtomically {
            try deleteRows(#Predicate<SDRecurringCommitmentEntity> { $0.id == id })
            try deleteRows(#Predicate<SDRecurringOccurrenceEntity> { $0.commitmentID == id })
            let incomeID: UUID? = id
            for budget in try modelContext.fetch(FetchDescriptor<SDBudget2Entity>(
                predicate: #Predicate { $0.salaryIncomeID == incomeID }
            )) {
                let policy = BudgetPeriodPolicy.calendarMonth(startDay: 1)
                budget.periodPolicyRaw = policy.storageKey
                budget.startDay = 1
                budget.salaryIncomeID = nil
                budget.updatedAt = Date()
            }
        }
    }

    func loadRecurringOccurrences(commitmentID: UUID) throws -> [RecurringOccurrence] {
        let descriptor = FetchDescriptor<SDRecurringOccurrenceEntity>(
            predicate: #Predicate { $0.commitmentID == commitmentID }
        )
        return try modelContext.fetch(descriptor).map { occurrence in
            RecurringOccurrence(
                id: occurrence.id,
                commitmentID: occurrence.commitmentID,
                transactionID: occurrence.transactionID,
                createdAt: occurrence.createdAt
            )
        }
    }

    func loadAllRecurringOccurrences() throws -> [RecurringOccurrence] {
        let descriptor = FetchDescriptor<SDRecurringOccurrenceEntity>()
        return try modelContext.fetch(descriptor).map { occurrence in
            RecurringOccurrence(
                id: occurrence.id,
                commitmentID: occurrence.commitmentID,
                transactionID: occurrence.transactionID,
                createdAt: occurrence.createdAt
            )
        }
    }

    func addRecurringOccurrence(_ occurrence: RecurringOccurrence) throws {
        let commitmentID = occurrence.commitmentID
        let transactionID = occurrence.transactionID
        let occurrenceID = occurrence.id
        try saveAtomically {
            // Das andere Gerät hat Doppelte zusammengeführt: Dieselbe
            // Zuordnung zeigt jetzt auf die behaltene Buchung.
            try deleteRows(#Predicate<SDRecurringOccurrenceEntity> {
                $0.id == occurrenceID && ($0.transactionID != transactionID || $0.commitmentID != commitmentID)
            })
            let rows = try modelContext.fetch(FetchDescriptor<SDRecurringOccurrenceEntity>(
                predicate: #Predicate { $0.commitmentID == commitmentID && $0.transactionID == transactionID }
            ))
            // Haben zwei Geräte dieselbe Zahlung zugeordnet, behalten beide
            // die kleinste ID. Sonst löschte jedes die Zuordnung des anderen.
            let survivorID = (rows.map(\.id) + [occurrence.id]).min(by: Self.idPrecedes)
            for row in rows where row.id != survivorID {
                modelContext.delete(row)
            }
            guard survivorID == occurrence.id, !rows.contains(where: { $0.id == survivorID }) else { return }
            modelContext.insert(SDRecurringOccurrenceEntity(
                id: occurrence.id,
                commitmentID: commitmentID,
                transactionID: transactionID,
                createdAt: occurrence.createdAt
            ))
        }
    }

    func deleteRecurringOccurrence(id: UUID) throws {
        let descriptor = FetchDescriptor<SDRecurringOccurrenceEntity>(
            predicate: #Predicate { $0.id == id }
        )
        for entity in try modelContext.fetch(descriptor) {
            modelContext.delete(entity)
        }
        try modelContext.saveIfNeeded()
    }
}
