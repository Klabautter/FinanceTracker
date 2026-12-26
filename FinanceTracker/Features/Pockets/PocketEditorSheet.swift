import SwiftUI

struct PocketEditorSheet: View {
    let model: PocketsModel
    let editing: TransactionCollection?

    @State private var input: PocketEditorInput
    @Environment(\.dismiss) private var dismiss

    init(model: PocketsModel, editing: TransactionCollection?) {
        self.model = model
        self.editing = editing
        _input = State(initialValue: editing.map { PocketEditorInput(collection: $0) } ?? PocketEditorInput())
    }

    private var validationError: PocketEditorValidationError? {
        input.validationError()
    }

    var body: some View {
        AdaptiveSheet(title: editing == nil ? String(localized: "Neue Sammlung") : String(localized: "Sammlung bearbeiten")) {
            Form {
                Section {
                    LabeledTextField(title: String(localized: "Name"), example: String(localized: "z. B. Urlaub in Italien"), text: $input.name)
                        .accessibilityIdentifier("pocket-name-field")
                    // Der Picker zeigt das gewählte Symbol selbst.
                    LabeledContent("Symbol") {
                        FinanceIconPicker(selection: $input.systemIconName)
                    }
                }
                .untitledSection()

                Section("Zeitraum") {
                    DatePicker("Von", selection: $input.startDateInclusive, displayedComponents: .date)
                    DatePicker("Bis (einschließlich)", selection: $input.endDateInclusive, displayedComponents: .date)
                }

                Section("Konten und Karten") {
                    let accounts = model.selectableAccounts(for: editing)
                    switch ScreenState(load: model.loadState, hasContent: !accounts.isEmpty) {
                    case .loading:
                        EmptyView()
                    case .failed:
                        InlineNotice(message: String(localized: "Konten konnten nicht geladen werden."), tone: .critical)
                        Button("Erneut versuchen") { Task { await model.load() } }
                    case .empty:
                        Label("Es gibt kein aktives Konto und keine aktive Karte.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppPalette.warning)
                    case .content:
                        ForEach(accounts) { account in
                            Toggle(isOn: Binding(
                                get: { input.selectedAccountIDs.contains(account.id) },
                                set: { selected in
                                    if selected {
                                        input.selectedAccountIDs.insert(account.id)
                                    } else {
                                        input.selectedAccountIDs.remove(account.id)
                                    }
                                }
                            )) {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(account.name)
                                        Text(account.hasExternalIdentifier
                                             ? "\(account.type.displayName) · \(account.currency.rawValue) · \(account.presentationIdentifier)"
                                             : "\(account.type.displayName) · \(account.currency.rawValue)")
                                            .font(AppTypography.metadata)
                                            .foregroundStyle(.secondary)
                                        if !account.isActive {
                                            Text("Getrennt")
                                                .font(AppTypography.metadata)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: {
                                    ColorDot(token: model.accountColors[account.id])
                                }
                            }
                            // Das Label mit Konto und Farbpunkt benennt den Schalter nicht.
                            .accessibilityLabel(account.isActive ? account.name : String(localized: "\(account.name), getrennt"))
                        }
                    }
                }

                Section {
                    Label(
                        "Transaktionen werden automatisch nach Zeitraum und Konten zugeordnet.",
                        systemImage: "wand.and.stars"
                    )
                }
                .untitledSection()

                if let message = model.actionError ?? validationError?.message {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(AppPalette.critical)
                    }
                    .untitledSection()
                }
            }
            .financeFormStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                        .disabled(model.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        Task {
                            if await model.save(input: input, replacing: editing) { dismiss() }
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(validationError != nil || model.isSaving)
                    .accessibilityIdentifier("pocket-save-button")
                }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 580)
        #endif
        .interactiveDismissDisabled(model.isSaving)
    }
}
