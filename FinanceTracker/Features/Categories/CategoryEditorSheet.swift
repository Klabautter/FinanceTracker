import SwiftUI

struct CategoryEditorSheet: View {
    let dependencies: any HasCategoryRepository
    /// Existierende Kategorie = Bearbeiten, nil = Neu anlegen.
    let editing: Category?
    let onSaved: () -> Void
    /// Neu angelegte Kategorie zurückgeben, z. B. um sie direkt einer
    /// Buchung zuzuordnen.
    var onCreated: ((Category) -> Void)? = nil
    /// Vorbelegung für eine neue Kategorie (z. B. ein Vorschlag).
    var suggestedName: String? = nil
    var suggestedParentID: UUID? = nil

    @State private var model: CategoryEditorModel
    @Environment(\.dismiss) private var dismiss

    init(
        dependencies: any HasCategoryRepository,
        editing: Category?,
        onSaved: @escaping () -> Void,
        onCreated: ((Category) -> Void)? = nil,
        suggestedName: String? = nil,
        suggestedParentID: UUID? = nil
    ) {
        self.dependencies = dependencies
        self.editing = editing
        self.onSaved = onSaved
        self.onCreated = onCreated
        self.suggestedName = suggestedName
        self.suggestedParentID = suggestedParentID
        _model = State(initialValue: CategoryEditorModel(dependencies: dependencies, editing: editing))
    }

    /// iPhone: die Farben so, wie Kategorien dort erscheinen.
    private static func swatchColor(_ token: CategoryColorToken) -> Color {
        #if os(iOS)
        token.pastel
        #else
        token.color
        #endif
    }

    var body: some View {
        @Bindable var model = model
        AdaptiveSheet(title: editing == nil ? String(localized: "Neue Kategorie") : String(localized: "Kategorie bearbeiten")) {
            Group {
                switch ScreenState(load: model.loadState, hasContent: model.hasLoadedContent) {
                case .loading:
                    LoadingStateView()
                case .failed(let message):
                    ErrorStateView(message: message) {
                        Task { await model.load(suggestedName: suggestedName, suggestedParentID: suggestedParentID) }
                    }
                case .empty, .content:
                    Form {
                        Section("Name") {
                            TextField("Kategoriename", text: $model.name)
                                .onSubmit { save() }
                        }

                        Section("Icon") {
                            // WP13: Kuratierter Picker statt roher SF-Symbol-Eingabe.
                            HStack {
                                #if os(iOS)
                                // Vorschau so, wie die Kategorie in Listen erscheint.
                                Circle()
                                    .fill(model.colorToken.pastel)
                                    .frame(width: 12, height: 12)
                                #else
                                Image(systemName: model.iconInput.isEmpty ? "tag" : model.iconInput)
                                    .foregroundStyle(model.colorToken.color)
                                    .frame(width: 28)
                                #endif
                                FinanceIconPicker(selection: $model.iconInput)
                            }
                        }

                        Section("Farbe") {
                            ColorSwatchPicker(
                                tokens: CategoryColorToken.allCases,
                                selection: $model.colorToken,
                                color: Self.swatchColor,
                                name: \.localizedName,
                                size: 22
                            )
                            .padding(.vertical, 4)
                            .accessibilityLabel("Farbe: \(model.colorToken.localizedName)")
                        }

                        Section {
                            Picker("Übergeordnete Kategorie", selection: $model.parentID) {
                                Text("Hauptkategorie").tag(UUID?.none)
                                ForEach(model.parents.filter { $0.id != editing?.id }) { parent in
                                    Text(parent.name).tag(UUID?.some(parent.id))
                                }
                            }
                            .disabled(editing != nil && editing?.parentID == nil && model.hasChildren(editing?.id))
                        } footer: {
                            if editing != nil && editing?.parentID == nil && model.hasChildren(editing?.id) {
                                Text("Hauptkategorien mit Unterkategorien bleiben Hauptkategorien.")
                            } else {
                                Text("Unterkategorien sind diejenigen, die Transaktionen zugewiesen werden.")
                            }
                        }

                        // Ladefehler und Speicher-/Eingabefehler getrennt
                        // (AGENTS #37), nie in einem Hinweis vermischt.
                        if let loadFailure = model.loadState.failureMessage {
                            Label(loadFailure, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(AppPalette.critical)
                        }
                        if let actionError = model.actionError {
                            Label(actionError, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(AppPalette.critical)
                        }
                    }
                }
            }
            .financeFormStyle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") { save() }
                        .disabled(!model.canSave)
                }
            }
            .task { await model.load(suggestedName: suggestedName, suggestedParentID: suggestedParentID) }
        }
        #if os(macOS)
        .frame(width: 420, height: 440)
        #endif
    }

    private func save() {
        Task {
            guard let category = await model.save() else { return }
            onSaved()
            if editing == nil { onCreated?(category) }
            dismiss()
        }
    }

    nonisolated static func comparisonKey(_ name: String) -> String {
        CategoryEditorModel.comparisonKey(name)
    }
}

/// Zustand, Laden und Speichern des Kategorie-Editors (Rule 1).
@MainActor
@Observable
final class CategoryEditorModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasCategoryRepository

    private let dependencies: Dependencies
    private let editing: Category?

    var name = ""
    var iconInput = "tag"
    var colorToken: CategoryColorToken = .blue
    var parentID: UUID?
    private(set) var parents: [Category] = []
    private(set) var existingNames: Set<String> = []
    private(set) var hasLoadedContent = false
    private(set) var loadState: LoadState = .idle
    private(set) var actionError: String?
    private var allCategories: [Category] = []

    var canSave: Bool { loadState == .loaded && !name.trimmingCharacters(in: .whitespaces).isEmpty }

    init(dependencies: Dependencies, editing: Category?) {
        self.dependencies = dependencies
        self.editing = editing
    }

    nonisolated static func comparisonKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    func hasChildren(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return allCategories.contains { $0.parentID == id }
    }

    func load(suggestedName: String? = nil, suggestedParentID: UUID? = nil) async {
        loadState = .loading
        defer { if loadState == .loading { loadState = .idle } }
        do {
            let all = try await dependencies.categoryRepository.categories()
            allCategories = all
            parents = all.filter { $0.parentID == nil }.sorted { $0.name < $1.name }
            existingNames = Set(all.filter { $0.id != editing?.id }.map { Self.comparisonKey($0.name) })
            if editing == nil {
                if let suggestedName, name.isEmpty { name = suggestedName }
                if let suggestedParentID, parentID == nil {
                    parentID = suggestedParentID
                    if let parent = all.first(where: { $0.id == suggestedParentID }) {
                        iconInput = parent.systemIconName
                        colorToken = parent.colorToken
                    }
                }
            }
            if let editing {
                name = editing.name
                iconInput = editing.systemIconName
                colorToken = editing.colorToken
                parentID = editing.parentID
            }
            hasLoadedContent = true
            loadState = .loaded
        } catch {
            loadState = .failed(String(localized: "Kategorien konnten nicht geladen werden."))
        }
    }

    /// Speichert und liefert die Kategorie; `nil` bei Eingabe- oder Speicherfehler.
    func save() async -> Category? {
        guard canSave else { return nil }
        if hasChildren(editing?.id), parentID != nil { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Keine zweite Kategorie gleichen Namens, sonst wächst die Liste mit
        // Dubletten, die Analyse und Budgets zerteilen.
        guard !existingNames.contains(Self.comparisonKey(trimmed)) else {
            actionError = String(localized: "Eine Kategorie „\(trimmed)“ gibt es schon.")
            return nil
        }
        let category = Category(
            id: editing?.id ?? UUID(),
            name: trimmed,
            systemIconName: iconInput.isEmpty ? "tag" : iconInput,
            colorToken: colorToken,
            parentID: parentID
        )
        do {
            try await dependencies.categoryRepository.upsert([category])
            actionError = nil
            return category
        } catch {
            actionError = String(localized: "Speichern fehlgeschlagen.")
            return nil
        }
    }
}
