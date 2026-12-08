import Foundation

/// Was eine Aktion der Prüfliste wirklich geschrieben hat, damit ⌘Z genau
/// das zurücknimmt (AGENTS #31): Kategorien der Buchungen, Annotationen
/// (Prüfstatus, Transfer-Typ) und angelegte oder geänderte Händler-Regeln.
///
/// Rückgängig setzt nur Felder zurück, die noch den geschriebenen Wert
/// tragen. Eine spätere Änderung an anderer Stelle (z. B. ein Bankabruf
/// oder eine neue Kategorie) wird dadurch nicht überschrieben.
struct ReviewUndoChange: Sendable {
    struct CategoryChange: Sendable {
        let transactionID: Transaction.ID
        let previous: Category.ID?
        let updated: Category.ID?
    }

    struct AnnotationChange: Sendable {
        let transactionID: Transaction.ID
        /// `nil`: Vorher gab es keine Annotation, Rückgängig löscht sie.
        let previous: TransactionAnnotation?
        let updated: TransactionAnnotation
    }

    struct RuleChange: Sendable {
        let ruleID: CategoryRule.ID
        /// `nil`: Die Regel ist neu, Rückgängig löscht sie wieder.
        let previous: CategoryRule?
        let updated: CategoryRule
    }

    var categories: [CategoryChange] = []
    var annotations: [AnnotationChange] = []
    var rules: [RuleChange] = []

    var isEmpty: Bool { categories.isEmpty && annotations.isEmpty && rules.isEmpty }

    typealias Dependencies = any HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    /// Nimmt die Änderung zurück: Regeln zuerst (sonst ordnet eine noch
    /// vorhandene Regel beim nächsten Import gleich wieder zu), dann
    /// Annotationen und Kategorien.
    func revert(using dependencies: Dependencies) async throws {
        for change in rules.reversed() {
            if let previous = change.previous {
                try await dependencies.ruleRepository.upsert([previous])
            } else {
                try await dependencies.ruleRepository.delete(id: change.ruleID)
            }
        }
        for change in annotations.reversed() {
            if let previous = change.previous {
                try await dependencies.transactionAnnotationRepository.upsert([previous])
            } else {
                try await dependencies.transactionAnnotationRepository.delete(transactionID: change.transactionID)
            }
        }
        try await writeCategories(
            categories.reversed().map { ($0.transactionID, expected: $0.updated, target: $0.previous) },
            using: dependencies
        )
    }

    /// Wiederholt die Änderung mit denselben Werten.
    func apply(using dependencies: Dependencies) async throws {
        try await writeCategories(
            categories.map { ($0.transactionID, expected: $0.previous, target: $0.updated) },
            using: dependencies
        )
        if !annotations.isEmpty {
            try await dependencies.transactionAnnotationRepository.upsert(annotations.map(\.updated))
        }
        if !rules.isEmpty {
            try await dependencies.ruleRepository.upsert(rules.map(\.updated))
        }
    }

    private func writeCategories(
        _ changes: [(Transaction.ID, expected: Category.ID?, target: Category.ID?)],
        using dependencies: Dependencies
    ) async throws {
        guard !changes.isEmpty else { return }
        let stored = try await dependencies.transactionRepository.transactions(ids: Set(changes.map(\.0)))
        var byID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date()
        var touched: [Transaction.ID] = []
        for change in changes {
            guard var transaction = byID[change.0], transaction.categoryID == change.expected else { continue }
            transaction.categoryID = change.target
            transaction.updatedAt = now
            byID[change.0] = transaction
            if !touched.contains(change.0) { touched.append(change.0) }
        }
        let updates = touched.compactMap { byID[$0] }
        if !updates.isEmpty {
            try await dependencies.transactionRepository.upsert(updates)
        }
    }

    mutating func append(_ other: ReviewUndoChange) {
        categories += other.categories
        annotations += other.annotations
        rules += other.rules
    }
}
