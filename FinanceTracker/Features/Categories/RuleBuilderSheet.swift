import SwiftUI

/// Rule Builder V1 (Roadmap #55–57): verständliche Bedingungen, Ziel-
/// Kategorie, Live-Preview über Pushdown-Query, keine nackten Prioritäten.
struct RuleBuilderSheet: View {
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasRuleRepository & HasTransactionRepository

    let dependencies: Dependencies
    let onSaved: () -> Void

    @State private var model: RuleBuilderModel
    @Environment(\.dismiss) private var dismiss

    init(dependencies: Dependencies, onSaved: @escaping () -> Void) {
        self.dependencies = dependencies
        self.onSaved = onSaved
        _model = State(initialValue: RuleBuilderModel(dependencies: dependencies))
    }

    var body: some View {
        AdaptiveSheet(title: String(localized: "Neue Regel")) {
            Form {
                Section("Wenn") {
                    Picker("Bedingung", selection: $model.conditionType) {
                        ForEach(RuleBuilderModel.ConditionType.allCases) { type in
                            Text(type.title).tag(type)
                        }
                    }
                    TextField("Wert", text: $model.conditionValue)
                        .onSubmit { Task { await model.loadPreview() } }
                }

                Section("Dann Kategorie") {
                    CategorySelectionPicker(
                        title: String(localized: "Kategorie"),
                        selection: $model.selectedCategoryID,
                        categories: model.categories,
                        dependencies: dependencies,
                        noneTitle: String(localized: "Bitte auswählen")
                    )
                }

                Section("Vorschau") {
                    if model.isPreviewLoading {
                        Text("Prüfe Treffer …")
                            .foregroundStyle(.secondary)
                    } else if let preview = model.preview {
                        (preview.totalCount == 1
                            ? Text("Diese Regel trifft auf 1 Transaktion zu.")
                            : Text("Diese Regel trifft auf \(preview.totalCount) Transaktionen zu."))
                            .font(.callout.weight(.medium))

                        ForEach(preview.samples.prefix(5)) { txn in
                            HStack {
                                Text(txn.effectiveMerchantName)
                                    .lineLimit(1)
                                Spacer()
                                MoneyText(money: txn.amount, signed: true)
                                    .font(.callout.monospacedDigit())
                            }
                            .font(AppTypography.metadata)
                        }

                        if preview.totalCount > preview.samples.count {
                            Text("… und \(preview.totalCount - preview.samples.count) weitere")
                                .font(AppTypography.compactMetadata)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Wert eingeben, um Treffer zu sehen.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage = model.loadState.failureMessage ?? model.actionError {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.critical)
                }
            }
            .financeFormStyle()
            .loadingLine(while: model.isPreviewLoading)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") { Task { await save() } }
                        .disabled(!model.canSave || model.isSaving)
                }
            }
            .task { await model.loadCategories() }
        }
        #if os(macOS)
        .frame(width: 460, height: 480)
        #endif
    }

    private func save() async {
        guard await model.save() else { return }
        onSaved()
        dismiss()
    }
}

/// Zustand und Abläufe des Regel-Editors (AGENTS.md Regeln 1 und 37).
@MainActor
@Observable
final class RuleBuilderModel {
    typealias Dependencies = any HasCategoryRepository & HasChangeTracker & HasRuleRepository & HasTransactionRepository

    enum ConditionType: String, CaseIterable, Identifiable {
        case merchantContains
        case merchantEquals
        case descriptionContains
        var id: Self { self }

        var title: String {
            switch self {
            case .merchantContains: String(localized: "Händler enthält")
            case .merchantEquals: String(localized: "Händler ist")
            case .descriptionContains: String(localized: "Beschreibung enthält")
            }
        }
    }

    struct RulePreview: Sendable {
        let condition: RuleCondition
        var totalCount = 0
        /// Die neuesten Treffer.
        var samples: [Transaction] = []
    }

    var conditionType: ConditionType = .merchantContains
    var conditionValue = ""
    var selectedCategoryID: UUID?
    private(set) var categories: [Category] = []
    private var loadedPreview: RulePreview?
    private var conditionBeingChecked: RuleCondition?
    private(set) var isSaving = false
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?
    private let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var trimmedValue: String { conditionValue.trimmingCharacters(in: .whitespaces) }

    var canSave: Bool { !trimmedValue.isEmpty && selectedCategoryID != nil }

    private var condition: RuleCondition {
        switch conditionType {
        case .merchantContains: .merchantContains(trimmedValue)
        case .merchantEquals: .merchantEquals(trimmedValue)
        case .descriptionContains: .descriptionContains(trimmedValue)
        }
    }

    /// Nur die Vorschau zur gerade eingegebenen Bedingung.
    var preview: RulePreview? {
        loadedPreview?.condition == condition ? loadedPreview : nil
    }

    var isPreviewLoading: Bool { conditionBeingChecked == condition }

    func loadCategories() async {
        loadState = .loading
        do {
            let all = try await dependencies.categoryRepository.categories()
            // WP12: Leaf-only: Regel-Zielkategorien sind zuweisbare Leaves.
            // Parents ohne Kinder verhalten sich als wählbares Leaf.
            categories = CategoryHierarchy().assignableCategories(in: all)
            if selectedCategoryID == nil, let firstLeaf = categories.first {
                selectedCategoryID = firstLeaf.id
            }
            loadState = .loaded
        } catch {
            loadState = .failed(String(localized: "Kategorien konnten nicht geladen werden."))
        }
    }

    func loadPreview() async {
        guard !trimmedValue.isEmpty else { return }
        let checked = condition
        conditionBeingChecked = checked
        defer { if conditionBeingChecked == checked { conditionBeingChecked = nil } }

        do {
            let result = try await Self.makePreview(of: checked, in: dependencies.transactionRepository)
            // Inzwischen geänderte Eingabe: Das Ergebnis gehört nicht mehr dazu.
            guard checked == condition else { return }
            loadedPreview = result
            actionError = nil
        } catch {
            guard checked == condition else { return }
            actionError = String(localized: "Vorschau konnte nicht geladen werden.")
        }
    }

    /// Prüft den Bestand mit derselben Regel-Engine, die später zuordnet.
    /// Eine Textsuche davor vergliche anders („H&M", „H & M").
    @concurrent
    private nonisolated static func makePreview(
        of condition: RuleCondition,
        in repository: any TransactionRepository
    ) async throws -> RulePreview {
        let rule = CategoryRuleEngine().compile([CategoryRule(priority: 0, condition: condition, categoryID: UUID())])
        var preview = RulePreview(condition: condition)
        for try await slice in repository.lightTransactionSlices() {
            let matches = slice.filter { rule.firstMatch(for: $0) != nil }
            preview.totalCount += matches.count
            preview.samples = Array((preview.samples + matches).sorted { $0.displayDate > $1.displayDate }.prefix(5))
        }
        return preview
    }

    /// Neue Nutzerregeln kommen hinter alle bestehenden, damit sie keine
    /// bestehende Zuordnung still überstimmen. `true` nach dem Speichern.
    func save() async -> Bool {
        guard let categoryID = selectedCategoryID, !trimmedValue.isEmpty else { return false }
        let condition = self.condition
        isSaving = true
        defer { isSaving = false }
        do {
            let existing = try await dependencies.ruleRepository.rules()
            let maxPriority = existing.map(\.priority).max() ?? 100
            let rule = CategoryRule(
                priority: maxPriority + 10,
                condition: condition,
                categoryID: categoryID,
                origin: .user
            )
            try await dependencies.ruleRepository.upsert([rule])
            dependencies.changeTracker.markChanged()
            actionError = nil
            return true
        } catch {
            actionError = String(localized: "Regel konnte nicht gespeichert werden.")
            return false
        }
    }
}
