import Foundation

/// Was eine Nutzeraktion an Buchungen geschrieben hat, damit ⌘Z genau das
/// zurücknimmt (AGENTS #31): Kategorien, Annotationen (Notiz, Tags,
/// Prüfstatus, Ausschluss, Typ) und Händler-Regeln. Gilt für
/// Transaktionsliste, Detail und Prüfliste.
///
/// Rückgängig und Wiederholen lesen den gespeicherten Stand neu und setzen
/// nur Felder, die noch den geschriebenen Wert tragen. Eine spätere Änderung
/// an anderer Stelle (Bankabruf, Bearbeiten-Formular, Regelverwaltung)
/// bleibt dadurch erhalten. Inzwischen gelöschte Kategorien und Tags kommen
/// nicht zurück: Der Verweis ginge ins Leere.
struct TransactionEditChange: Sendable {
    struct CategoryChange: Sendable {
        let transactionID: Transaction.ID
        let previous: Category.ID?
        let updated: Category.ID?
    }

    struct AnnotationChange: Sendable {
        /// `false`: Die Aktion hat die Annotation angelegt; Rückgängig löscht
        /// sie, sofern sonst nichts mehr darin steht.
        let existedBefore: Bool
        let previous: TransactionAnnotation
        let updated: TransactionAnnotation
    }

    struct RuleChange: Sendable {
        /// `nil`: Die Regel ist neu, Rückgängig löscht sie wieder.
        let previous: CategoryRule?
        let updated: CategoryRule
    }

    typealias Dependencies = any HasCategoryRepository & HasRuleRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    private(set) var categories: [CategoryChange] = []
    private(set) var annotations: [AnnotationChange] = []
    private(set) var rules: [RuleChange] = []

    var isEmpty: Bool { categories.isEmpty && annotations.isEmpty && rules.isEmpty }

    var transactionIDs: Set<Transaction.ID> {
        Set(categories.map(\.transactionID)).union(annotations.map(\.updated.transactionID))
    }

    mutating func append(_ other: TransactionEditChange) {
        categories += other.categories
        annotations += other.annotations
        rules += other.rules
    }

    // MARK: - Schreiben

    /// Ändert Kategorie und/oder Annotation der gespeicherten Buchungen in
    /// einem Vorgang (ganz oder gar nicht) und merkt sich die Änderung.
    /// Liefert die Buchungen, die es gibt, mit ihrer neuen Kategorie.
    @discardableResult
    mutating func write(
        _ ids: Set<Transaction.ID>,
        category: (@Sendable (Transaction) -> Category.ID?)? = nil,
        annotation: (@Sendable (inout TransactionAnnotation) -> Void)? = nil,
        using dependencies: Dependencies
    ) async throws -> [Transaction] {
        guard !ids.isEmpty else { return [] }
        var stored = try await dependencies.transactionRepository.transactions(ids: ids)
        let storedAnnotations = try await Self.annotationsByTransactionID(ids, using: dependencies)
        let now = Date()
        var written = TransactionEditChange()
        var rows: [Transaction] = []
        for index in stored.indices {
            let row = stored[index]
            if let annotation {
                let existing = storedAnnotations[row.id]
                let previous = existing ?? .legacyFallback(for: row)
                var updated = previous
                annotation(&updated)
                if !Self.hasSameValues(previous, updated) {
                    updated.updatedAt = now
                    written.annotations.append(
                        .init(existedBefore: existing != nil, previous: previous, updated: updated)
                    )
                }
            }
            if let category {
                let target = category(row)
                if target != row.categoryID {
                    written.categories.append(
                        .init(transactionID: row.id, previous: row.categoryID, updated: target)
                    )
                    stored[index].categoryID = target
                    stored[index].updatedAt = now
                    rows.append(stored[index])
                }
            }
        }
        if !written.isEmpty {
            try await dependencies.transactionRepository.save(rows, annotations: written.annotations.map(\.updated))
            append(written)
        }
        return stored
    }

    /// Speichert eine Händler-Regel, falls sie sich ändert.
    mutating func write(
        _ rule: CategoryRule,
        replacing existing: CategoryRule?,
        using dependencies: Dependencies
    ) async throws {
        guard rule != existing else { return }
        try await dependencies.ruleRepository.upsert([rule])
        rules.append(.init(previous: existing, updated: rule))
    }

    /// Merkt sich die Kategorie für den Händler dieser Buchung und ordnet
    /// dessen bislang unkategorisierte Buchungen zu. `false`, wenn sich für
    /// den Händler keine sichere Regel bilden lässt.
    mutating func learnMerchant(
        of transaction: Transaction,
        categoryID: Category.ID,
        using dependencies: Dependencies
    ) async throws -> Bool {
        guard let (rule, existing) = try await Self.merchantRule(
            for: transaction, categoryID: categoryID, using: dependencies
        ) else { return false }
        try await write(rule, replacing: existing, using: dependencies)
        let assignedIDs = try await dependencies.transactionRepository.assignCategoriesToUncategorized(
            matching: [rule],
            assignableCategoryIDs: [categoryID]
        ).assignedIDs
        categories += assignedIDs.map { .init(transactionID: $0, previous: nil, updated: categoryID) }
        return true
    }

    /// Die Lernregel für den Händler dieser Buchung und die gespeicherte
    /// Fassung, die sie ersetzt. `nil`, wenn der Händler nicht erkennbar ist.
    static func merchantRule(
        for transaction: Transaction,
        categoryID: Category.ID,
        using dependencies: Dependencies
    ) async throws -> (rule: CategoryRule, existing: CategoryRule?)? {
        let existingRules = try await dependencies.ruleRepository.rules()
        guard let rule = CategoryRule.makeFromCorrection(
            transaction: transaction,
            categoryID: categoryID,
            existingRules: existingRules
        ) else { return nil }
        return (rule, existingRules.first { $0.id == rule.id })
    }

    // MARK: - Rückgängig und Wiederholen

    /// Nimmt die Änderung zurück: Regeln zuerst (sonst ordnet eine noch
    /// vorhandene Regel beim nächsten Import gleich wieder zu).
    func revert(using dependencies: Dependencies) async throws {
        var stored = try await storedRules(using: dependencies)
        for change in rules.reversed() {
            guard let current = stored[change.updated.id] else { continue }
            if let previous = change.previous {
                stored[current.id] = try await move(current, from: change.updated, to: previous, using: dependencies)
            } else if current == change.updated {
                try await dependencies.ruleRepository.delete(id: current.id)
                stored[current.id] = nil
            }
        }
        try await moveTransactions(isUndo: true, using: dependencies)
    }

    /// Wiederholt die zurückgenommene Änderung.
    func apply(using dependencies: Dependencies) async throws {
        try await moveTransactions(isUndo: false, using: dependencies)
        var stored = try await storedRules(using: dependencies)
        for change in rules {
            if let previous = change.previous {
                guard let current = stored[change.updated.id] else { continue }
                stored[current.id] = try await move(current, from: previous, to: change.updated, using: dependencies)
            } else if stored[change.updated.id] == nil,
                      try await Self.categoryIDs(using: dependencies).contains(change.updated.categoryID) {
                try await dependencies.ruleRepository.upsert([change.updated])
                stored[change.updated.id] = change.updated
            }
        }
    }

    private func storedRules(using dependencies: Dependencies) async throws -> [CategoryRule.ID: CategoryRule] {
        guard !rules.isEmpty else { return [:] }
        return Dictionary(
            try await dependencies.ruleRepository.rules().map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func move(
        _ current: CategoryRule,
        from written: CategoryRule,
        to target: CategoryRule,
        using dependencies: Dependencies
    ) async throws -> CategoryRule {
        var target = target
        if target.categoryID != current.categoryID,
           try await !Self.categoryIDs(using: dependencies).contains(target.categoryID) {
            target.categoryID = written.categoryID
        }
        var rule = current
        Self.move(\.priority, of: &rule, from: written, to: target)
        Self.move(\.condition, of: &rule, from: written, to: target)
        Self.move(\.categoryID, of: &rule, from: written, to: target)
        Self.move(\.enabled, of: &rule, from: written, to: target)
        if rule != current {
            try await dependencies.ruleRepository.upsert([rule])
        }
        return rule
    }

    /// Inzwischen gelöschte Buchungen bleiben gelöscht.
    private func moveTransactions(isUndo: Bool, using dependencies: Dependencies) async throws {
        let ids = transactionIDs
        guard !ids.isEmpty else { return }
        var rows = Dictionary(
            try await dependencies.transactionRepository.transactions(ids: ids).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var storedAnnotations = try await Self.annotationsByTransactionID(ids, using: dependencies)
        let now = Date()
        let categoryIDs = categories.isEmpty ? [] : try await Self.categoryIDs(using: dependencies)
        let tagIDs = annotations.isEmpty ? [] : Set(try await dependencies.tagRepository.tags().map(\.id))

        var changedRowIDs: Set<Transaction.ID> = []
        for change in isUndo ? categories.reversed() : categories {
            let written = isUndo ? change.updated : change.previous
            let target = isUndo ? change.previous : change.updated
            guard var row = rows[change.transactionID], row.categoryID == written,
                  target.map(categoryIDs.contains) ?? true else { continue }
            row.categoryID = target
            row.updatedAt = now
            rows[row.id] = row
            changedRowIDs.insert(row.id)
        }

        var changedAnnotationIDs: Set<Transaction.ID> = []
        var obsoleteAnnotationIDs: Set<Transaction.ID> = []
        for change in isUndo ? annotations.reversed() : annotations {
            let id = change.updated.transactionID
            guard let row = rows[id] else { continue }
            let fallback = TransactionAnnotation.legacyFallback(for: row)
            let current = storedAnnotations[id] ?? fallback
            var annotation = current
            Self.moveValues(
                of: &annotation,
                from: isUndo ? change.updated : change.previous,
                to: isUndo ? change.previous : change.updated
            )
            if let ids = annotation.tagIDs, !tagIDs.isSuperset(of: ids) {
                annotation.tagIDs = ids.filter(tagIDs.contains)
            }
            guard annotation != current else { continue }
            annotation.updatedAt = now
            storedAnnotations[id] = annotation
            if isUndo, !change.existedBefore, Self.hasSameValues(annotation, fallback) {
                changedAnnotationIDs.remove(id)
                obsoleteAnnotationIDs.insert(id)
            } else {
                changedAnnotationIDs.insert(id)
            }
        }

        if !changedRowIDs.isEmpty || !changedAnnotationIDs.isEmpty {
            try await dependencies.transactionRepository.save(
                changedRowIDs.compactMap { rows[$0] },
                annotations: changedAnnotationIDs.compactMap { storedAnnotations[$0] }
            )
        }
        for id in obsoleteAnnotationIDs {
            try await dependencies.transactionAnnotationRepository.delete(transactionID: id)
        }
    }

    private static func categoryIDs(using dependencies: Dependencies) async throws -> Set<Category.ID> {
        Set(try await dependencies.categoryRepository.categories().map(\.id))
    }

    private static func annotationsByTransactionID(
        _ ids: Set<Transaction.ID>,
        using dependencies: Dependencies
    ) async throws -> [Transaction.ID: TransactionAnnotation] {
        Dictionary(
            try await dependencies.transactionAnnotationRepository.annotations(transactionIDs: ids)
                .map { ($0.transactionID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Feldweise setzen

    /// Setzt ein geändertes Feld auf `target`, sofern es noch den Wert aus
    /// `written` trägt.
    private static func move<Root, Value: Equatable>(
        _ field: WritableKeyPath<Root, Value>,
        of current: inout Root,
        from written: Root,
        to target: Root
    ) {
        guard written[keyPath: field] != target[keyPath: field],
              current[keyPath: field] == written[keyPath: field] else { return }
        current[keyPath: field] = target[keyPath: field]
    }

    private static func moveValues(
        of annotation: inout TransactionAnnotation,
        from written: TransactionAnnotation,
        to target: TransactionAnnotation
    ) {
        move(\.note, of: &annotation, from: written, to: target)
        move(\.reviewed, of: &annotation, from: written, to: target)
        move(\.excludedFromAnalytics, of: &annotation, from: written, to: target)
        move(\.manualKindOverride, of: &annotation, from: written, to: target)
        move(\.assignedTagIDs, of: &annotation, from: written, to: target)
    }

    private static func hasSameValues(_ lhs: TransactionAnnotation, _ rhs: TransactionAnnotation) -> Bool {
        var moved = lhs
        moveValues(of: &moved, from: lhs, to: rhs)
        return moved == lhs
    }
}

private extension TransactionAnnotation {
    /// „Keine Tags“ kommt als `nil` aus dem Speicher, auch wenn eine leere
    /// Liste geschrieben wurde.
    var assignedTagIDs: [UUID] {
        get { tagIDs ?? [] }
        set { tagIDs = newValue }
    }
}

extension UndoService {
    /// Legt eine Änderung als einen Schritt im gemeinsamen Verlauf ab.
    /// `didRun` läuft nach jedem Rückgängig und Wiederholen, mit der Meldung,
    /// falls es fehlschlug.
    func register(
        _ change: TransactionEditChange,
        name: String,
        owner: AnyObject,
        using dependencies: TransactionEditChange.Dependencies,
        didRun: @escaping @MainActor (_ failure: String?) async -> Void
    ) {
        guard !change.isEmpty else { return }
        register(
            name: name,
            owner: owner,
            revert: {
                do {
                    try await change.revert(using: dependencies)
                } catch {
                    await didRun(String(localized: "Rückgängig konnte nicht angewendet werden."))
                    throw error
                }
                await didRun(nil)
            },
            apply: {
                do {
                    try await change.apply(using: dependencies)
                } catch {
                    await didRun(String(localized: "Änderung konnte nicht gespeichert werden."))
                    throw error
                }
                await didRun(nil)
            }
        )
    }
}
