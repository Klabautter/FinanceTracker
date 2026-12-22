import SwiftUI

/// Konto anlegen oder bearbeiten: Name, Typ, Währung, Anfangsbestand.
/// Bargeld („Geldbeutel") und Konten ohne Anbindung bekommen damit einen
/// echten Kontostand; Buchungen trägt der Nutzer manuell ein oder
/// importiert sie per Datei.
struct AccountEditorSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasChangeTracker

    let dependencies: Dependencies
    let editing: Account?
    let onSaved: () -> Void

    @State private var model: AccountEditorModel
    @Environment(\.dismiss) private var dismiss

    init(
        dependencies: Dependencies,
        editing: Account? = nil,
        transactionCount: Int = 0,
        onSaved: @escaping () -> Void
    ) {
        self.dependencies = dependencies
        self.editing = editing
        self.onSaved = onSaved
        _model = State(initialValue: AccountEditorModel(
            dependencies: dependencies,
            draft: AccountEditorDraft(
                editing: editing,
                transactionCount: transactionCount,
                baseCurrency: dependencies.baseCurrency
            )
        ))
    }

    var body: some View {
        AdaptiveSheet(
            title: editing == nil ? String(localized: "Neues Konto") : String(localized: "Konto bearbeiten"),
            subtitle: editing == nil ? String(localized: "Bargeld oder ohne Bankanbindung") : nil
        ) {
            Form {
                Section {
                    LabeledTextField(title: String(localized: "Name"), example: String(localized: "z. B. Geldbeutel"), text: $model.draft.name)
                        .accessibilityLabel("Kontoname")
                    Picker("Typ", selection: $model.draft.type) {
                        ForEach(AccountType.allCases, id: \.self) { type in
                            Label(type.displayName, systemImage: type.systemImage).tag(type)
                        }
                    }
                    .accessibilityLabel("Kontotyp")
                    Picker("Währung", selection: $model.draft.currency) {
                        ForEach(CurrencyCode.offered, id: \.self) { currency in
                            Text(currency.rawValue).tag(currency)
                        }
                    }
                    .disabled(!model.draft.canChangeCurrency)
                    .accessibilityLabel("Kontowährung")
                    if !model.draft.canChangeCurrency {
                        Text("Die Währung ist festgelegt, weil bereits Transaktionen vorhanden sind oder die Bank sie vorgibt.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                }
                .untitledSection()

                Section {
                    Toggle("Anfangsbestand festlegen", isOn: $model.draft.hasOpeningBalance)
                        .accessibilityLabel("Anfangsbestand festlegen")
                    if model.draft.hasOpeningBalance {
                        DecimalInputField(title: String(localized: "Anfangsbestand"), currency: model.draft.currency, value: $model.draft.openingBalance)
                        DatePicker("Stand am", selection: $model.draft.openingBalanceDate, displayedComponents: .date)
                            .accessibilityLabel("Stichtag des Anfangsbestands")
                    }
                } header: {
                    Text("Kontostand")
                } footer: {
                    Text("Der Anfangsbestand ist der Stand zu Beginn des gewählten Tages. Transaktionen ab diesem Tag verändern den aktuellen Stand.")
                }

                Section {
                    Toggle("Nicht zum Gesamtstand zählen", isOn: $model.draft.excludedFromTotal)
                        .accessibilityLabel("Konto nicht zum Gesamtstand zählen")
                        .accessibilityIdentifier("account-editor-exclude-total")
                } footer: {
                    Text("Der Stand bleibt beim Konto sichtbar, zählt aber auch nicht zur Reichweite.")
                }
                .untitledSection()

                Section {
                    Toggle("In der Kontenliste ausblenden", isOn: $model.draft.isHiddenInList)
                        .accessibilityLabel("Konto in der Kontenliste ausblenden")
                        .accessibilityIdentifier("account-editor-hide-in-list")
                } footer: {
                    Text("Für Konten, die du nicht mehr nutzt. Transaktionen, Stand und Gesamtstand bleiben unverändert; ausgeblendete Konten findest du unten in der Kontenliste.")
                }
                .untitledSection()

                if let actionError = model.actionError {
                    Section {
                        Label(actionError, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppPalette.warning)
                    }
                    .untitledSection()
                }
            }
            .financeFormStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? String(localized: "Anlegen") : String(localized: "Speichern")) {
                        Task { await save() }
                    }
                    .disabled(!model.draft.canSave || model.isSaving)
                    .accessibilityIdentifier("account-editor-save")
                }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 520)
        #endif
    }

    private func save() async {
        guard await model.save() else { return }
        onSaved()
        dismiss()
    }
}

/// Speichern des Konto-Editors außerhalb des Views (AGENTS.md Regel 1).
@MainActor
@Observable
final class AccountEditorModel {
    /// Nur, was dieses Model nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasChangeTracker

    var draft: AccountEditorDraft
    private(set) var actionError: String?
    private(set) var isSaving = false
    private let dependencies: Dependencies

    init(dependencies: Dependencies, draft: AccountEditorDraft) {
        self.dependencies = dependencies
        self.draft = draft
    }

    /// `true`, wenn das Konto gespeichert wurde.
    func save() async -> Bool {
        guard draft.canSave else {
            actionError = draft.validationMessage
            return false
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await dependencies.accountRepository.upsert([draft.makeAccount()])
            dependencies.changeTracker.markChanged()
            actionError = nil
            return true
        } catch {
            actionError = String(localized: "Das Konto konnte nicht gespeichert werden.")
            return false
        }
    }
}
