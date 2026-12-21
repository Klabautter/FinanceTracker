import Foundation

struct CategoryGroup: Identifiable, Hashable, Sendable {
    let parent: Category
    let children: [CategoryWithCount]
    let totalCount: Int

    var id: UUID { parent.id }
}

struct CategoryWithCount: Identifiable, Hashable, Sendable {
    let category: Category
    let ownCount: Int

    var id: UUID { category.id }
}

/// Warum eine Kategorie gerade nicht gelöscht werden kann.
struct CategoryDeletionBlock: Equatable {
    enum Reason: Equatable {
        /// Oberkategorie mit Unterkategorien: Weder Löschen noch Verschieben
        /// ist möglich, solange Unterkategorien an ihr hängen.
        case hasSubcategories
        /// Einzige Kategorie eines oder mehrerer Budgets.
        case onlyCategoryOfBudgets
    }

    let reason: Reason
    let message: String
}

@MainActor
@Observable
final class CategoriesModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasMerchantRepository & HasRuleRepository & HasTransactionRepository

    let dependencies: Dependencies

    private(set) var groups: [CategoryGroup] = []
    private(set) var rules: [CategoryRule] = []
    private(set) var categoryNamesByID: [UUID: String] = [:]
    /// Händlernamen für Regeln, die an einem erkannten Händler hängen.
    private(set) var merchantNamesByID: [UUID: String] = [:]
    /// Laden der Kategorien (AGENTS #37); Eingabe-, Speicher- und
    /// Löschfehler stehen getrennt in `actionError`.
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?
    var isLoading: Bool { loadState.isLoading }
    /// Hinweis, warum eine Kategorie gerade nicht gelöscht werden kann.
    private(set) var deletionBlock: CategoryDeletionBlock?
    var deletionBlockedMessage: String? { deletionBlock?.message }
    private(set) var isApplyingRules = false
    private(set) var applyResultMessage: String?

    var dataRevision: Int { dependencies.changeTracker.revision }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// Während eines Ladens kam ein weiterer Anstoß: danach erneut laden.
    @ObservationIgnored private var reloadRequested = false

    func load() async {
        guard !isLoading else {
            reloadRequested = true
            return
        }
        loadState = .loading
        var failure: String?
        defer { loadState = failure.map { .failed($0) } ?? .loaded }
        reloadRequested = false
        failure = await loadOnce()
        while reloadRequested {
            reloadRequested = false
            // Eigener Task: Wer das erste Laden begonnen hat, kann schon
            // abgebrochen sein; der spätere Anstoß gilt trotzdem.
            failure = await Task { await self.loadOnce() }.value
        }
    }

    private func loadOnce() async -> String? {
        do {
            async let categoriesTask = dependencies.categoryRepository.categories()
            async let rulesTask = dependencies.ruleRepository.rules()
            // WP20/§145: Usage-Counts per Pushdown statt Full-History-Txns.
            async let usageTask = dependencies.categoryRepository.usageCounts()

            let categories = try await categoriesTask.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            let fetchedRules = try await rulesTask
            let countsByID = try await usageTask
            merchantNamesByID = Dictionary(
                (try await dependencies.merchantRepository.merchants()).map { ($0.id, $0.displayName) },
                uniquingKeysWith: { first, _ in first }
            )

            buildGroups(categories: categories, countsByID: countsByID)
            categoryNamesByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
            rules = CategoryRuleEngine().orderedRules(fetchedRules)
            return nil
        } catch {
            return String(localized: "Die Kategorien konnten nicht geladen werden.")
        }
    }

    /// Was die Regel prüft: bei Händler-Regeln mit dem Händlernamen statt
    /// einer internen Kennung.
    func conditionText(for rule: CategoryRule) -> String {
        if case .merchantIDEquals(let merchantID) = rule.condition {
            return merchantNamesByID[merchantID].map { String(localized: "Händler ist „\($0)“") }
                ?? String(localized: "Händler (nicht mehr vorhanden)")
        }
        return rule.condition.displayText
    }

    func ruleDetailText(for rule: CategoryRule) -> String {
        let category = categoryNamesByID[rule.categoryID] ?? String(localized: "Unbekannte Kategorie")
        return rule.origin == .user
            ? String(localized: "→ \(category) · deine Regel")
            : String(localized: "→ \(category) · Standardregel")
    }

    func toggleRule(_ rule: CategoryRule) async {
        var updated = rule
        updated.enabled.toggle()
        await persist(updated)
    }

    func deleteRule(_ rule: CategoryRule) async {
        actionError = nil
        do {
            try await dependencies.ruleRepository.delete(id: rule.id)
            rules.removeAll { $0.id == rule.id }
            dependencies.changeTracker.markChanged()
        } catch {
            actionError = String(localized: "Die Regel konnte nicht gelöscht werden.")
        }
    }

    // MARK: - Category CRUD (Roadmap #47–50)

    func createCategory(name: String, icon: String, color: CategoryColorToken, parentID: UUID?) async {
        actionError = nil
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            actionError = String(localized: "Bitte einen Namen eingeben.")
            return
        }
        let category = Category(
            name: trimmed,
            systemIconName: icon.isEmpty ? "tag" : icon,
            colorToken: color,
            parentID: parentID
        )
        do {
            try await dependencies.categoryRepository.upsert([category])
            dependencies.changeTracker.markChanged()
            await load()
        } catch {
            actionError = String(localized: "Kategorie konnte nicht erstellt werden.")
        }
    }

    func update(_ category: Category) async {
        actionError = nil
        do {
            try await dependencies.categoryRepository.upsert([category])
            dependencies.changeTracker.markChanged()
            await load()
        } catch {
            actionError = String(localized: "Kategorie konnte nicht gespeichert werden.")
        }
    }

    /// Unterkategorien einer Oberkategorie (leer für Unterkategorien).
    func subcategories(of category: Category) -> [Category] {
        guard category.parentID == nil else { return [] }
        return groups.first { $0.parent.id == category.id }?.children.map(\.category) ?? []
    }

    /// Erster Schritt des Löschens: `true`, wenn die Rückfrage (ohne
    /// Kategorie setzen oder verschieben) erscheinen darf. Eine
    /// Oberkategorie mit Unterkategorien lässt sich auf keinem der beiden
    /// Wege löschen; statt einer Rückfrage, die ins Leere führt, erklärt
    /// `deletionBlock`, dass erst die Unterkategorien umziehen müssen.
    func requestDeletion(of category: Category) -> Bool {
        actionError = nil
        if let block = subcategoryBlock(for: category) {
            deletionBlock = block
            return false
        }
        return true
    }

    /// Löscht eine Kategorie. Parent-Kategorien mit Kindern werden
    /// abgelehnt (erst Kinder entfernen oder verschieben).
    func delete(_ category: Category, reassignTo newCategoryID: UUID?) async {
        actionError = nil
        if let block = subcategoryBlock(for: category) {
            deletionBlock = block
            return
        }

        do {
            // Räumt Buchungen, Splits, Fixkosten, Budgets und Regeln mit auf.
            try await DeleteCategory(
                categoryRepository: dependencies.categoryRepository,
                budgetRepository: dependencies.budgetRepository
            )(category.id, reassignTo: newCategoryID)
            dependencies.changeTracker.markChanged()
            await load()
        } catch DeleteCategoryError.onlyCategoryOfBudgets(let budgetNames) {
            let names = budgetNames.map { "„\($0)“" }.joined(separator: ", ")
            let message = budgetNames.count == 1
                ? String(localized: "„\(category.name)“ ist die einzige Kategorie des Budgets \(names). Verschiebe sie beim Löschen zu einer anderen Kategorie oder ändere zuerst das Budget.")
                : String(localized: "„\(category.name)“ ist die einzige Kategorie der Budgets \(names). Verschiebe sie beim Löschen zu einer anderen Kategorie oder ändere zuerst die Budgets.")
            deletionBlock = CategoryDeletionBlock(reason: .onlyCategoryOfBudgets, message: message)
        } catch {
            actionError = String(localized: "Kategorie konnte nicht gelöscht werden.")
        }
    }

    func dismissDeletionBlocked() {
        deletionBlock = nil
    }

    private func subcategoryBlock(for category: Category) -> CategoryDeletionBlock? {
        let children = subcategories(of: category)
        guard !children.isEmpty else { return nil }
        let message = children.count == 1
            ? String(localized: "„\(category.name)“ hat noch die Unterkategorie „\(children[0].name)“. Ordne sie über „Bearbeiten“ einer anderen Oberkategorie zu oder lösche sie, danach lässt sich „\(category.name)“ löschen.")
            : String(localized: "„\(category.name)“ hat noch \(children.count) Unterkategorien. Ordne sie über „Bearbeiten“ einer anderen Oberkategorie zu oder lösche sie, danach lässt sich „\(category.name)“ löschen.")
        return CategoryDeletionBlock(reason: .hasSubcategories, message: message)
    }

    func dismissActionError() {
        actionError = nil
    }

    func transactionCount(for category: Category) -> Int {
        if category.parentID == nil {
            return groups.first { $0.parent.id == category.id }?.totalCount ?? 0
        }
        return groups.flatMap(\.children).first { $0.category.id == category.id }?.ownCount ?? 0
    }

    func applyRulesToAllTransactions() async {
        guard !isApplyingRules else { return }
        isApplyingRules = true
        defer { isApplyingRules = false }

        do {
            let categories = try await dependencies.categoryRepository.categories()
            let assignableCategoryIDs = Set(
                CategoryHierarchy().assignableCategories(in: categories).map(\.id)
            )
            let changedIDs = try await dependencies.transactionRepository.assignCategoriesToUncategorized(
                matching: rules,
                assignableCategoryIDs: assignableCategoryIDs
            )
            if !changedIDs.isEmpty {
                dependencies.changeTracker.markChanged()
            }
            applyResultMessage = changedIDs.isEmpty
                ? String(localized: "Keine Transaktionen ohne Kategorie gefunden.")
                : String(localized: "\(changedIDs.count) Transaktionen kategorisiert.")
        } catch {
            applyResultMessage = String(localized: "Regeln konnten nicht angewendet werden.")
        }
    }

    private func persist(_ rule: CategoryRule) async {
        actionError = nil
        do {
            try await dependencies.ruleRepository.upsert([rule])
            if let index = rules.firstIndex(where: { $0.id == rule.id }) {
                rules[index] = rule
            }
        } catch {
            actionError = String(localized: "Die Regel konnte nicht gespeichert werden.")
        }
    }

    private func buildGroups(categories: [Category], countsByID: [UUID: Int]) {
        let parents = categories.filter { $0.parentID == nil }
        groups = parents.map { parent in
            let children = categories.filter { $0.parentID == parent.id }
            let childrenWithCounts = children.map { CategoryWithCount(category: $0, ownCount: countsByID[$0.id] ?? 0) }
            let childrenSum = children.reduce(into: 0) { partial, child in
                partial += countsByID[child.id] ?? 0
            }
            return CategoryGroup(
                parent: parent,
                children: childrenWithCounts,
                totalCount: (countsByID[parent.id] ?? 0) + childrenSum
            )
        }
    }
}
