import SwiftUI

/// Manual Transaction Quick-Add (Roadmap #73/#74):
/// Ausgabe/Einnahme auf ein Konto, Transfer als From/To-Paar.
struct AddTransactionSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasRuleRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    let dependencies: Dependencies
    let onSaved: () -> Void
    /// Zählt erfolgreiche Speichervorgänge (haptische Bestätigung).
    @State private var saveCount = 0

    @State private var model: AddTransactionModel
    @Environment(\.dismiss) private var dismiss

    /// `editing` gesetzt = bestehende manuelle Buchung bearbeiten.
    init(dependencies: Dependencies, editing: Transaction? = nil, onSaved: @escaping () -> Void) {
        self.dependencies = dependencies
        self.onSaved = onSaved
        _model = State(initialValue: AddTransactionModel(dependencies: dependencies, editing: editing))
    }

    /// Gleichnamige Konten erhalten ihre Kennung, damit sie im Menü
    /// unterscheidbar sind.
    private func accountTitle(_ account: Account) -> String {
        let sameName = model.accounts.filter { $0.name == account.name }.count
        return sameName > 1 ? "\(account.name) · \(account.presentationIdentifier)" : account.name
    }

    @State private var createsCategory = false
    #if os(iOS)
    @FocusState private var amountFocused: Bool
    #endif

    var body: some View {
        AdaptiveSheet(title: model.isEditing ? String(localized: "Transaktion bearbeiten") : String(localized: "Neue Transaktion")) {
            Form {
                #if os(iOS)
                // iPhone: Der Betrag ist das Wichtigste und steht groß oben,
                // die Art direkt darunter; die Zifferntastatur ist sofort da.
                amountHeroSection
                #else
                Section {
                    Picker("Art", selection: $model.draft.kind) {
                        // Beim Bearbeiten bleibt es eine Einzelbuchung, ein
                        // Transfer wäre ein Paar aus zwei Buchungen.
                        ForEach(AddTransactionModel.EntryKind.allCases.filter { !model.isEditing || $0 != .transfer }) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Transaktionsart")
                    .onChange(of: model.draft.kind) { model.dropUnavailableCategory() }

                    TextField("Betrag", text: $model.draft.amountText, prompt: Text("0,00"))
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .font(.title3.monospacedDigit())
                        .accessibilityLabel("Betrag")
                    DecimalInputEcho(text: model.draft.amountText, locale: model.locale)
                }
                .untitledSection()

                #endif

                if model.accounts.isEmpty, !model.isLoading {
                    Section {
                        InlineNotice(
                            message: String(localized: "Eine Transaktion braucht ein Konto. Leg hier ein Bargeld-Konto an oder verbinde später unter „Konten“ deine Bank."),
                            tone: .warning
                        )
                        Button {
                            Task { await model.createCashAccount() }
                        } label: {
                            Label("Bargeld-Konto anlegen", systemImage: "banknote")
                        }
                        .accessibilityHint("Legt ein Konto „Bargeld“ an und wählt es aus")
                    }
                    .untitledSection()
                }

                Section("Details") {
                    if model.draft.kind == .transfer {
                        Picker("Von Konto", selection: $model.transferDraft.fromAccountID) {
                            Text("Bitte auswählen").tag(UUID?.none)
                            ForEach(model.accounts) { account in
                                ColorMenuLabel(title: accountTitle(account), token: model.accountColors[account.id])
                                    .tag(UUID?.some(account.id))
                            }
                        }

                        Picker("Nach Konto", selection: $model.transferDraft.toAccountID) {
                            Text("Bitte auswählen").tag(UUID?.none)
                            ForEach(model.accounts) { account in
                                ColorMenuLabel(title: accountTitle(account), token: model.accountColors[account.id])
                                    .tag(UUID?.some(account.id))
                            }
                        }
                    } else {
                        TextField("Händler / Beschreibung", text: $model.draft.merchant)

                        Picker("Konto", selection: $model.draft.accountID) {
                            Text("Bitte auswählen").tag(UUID?.none)
                            ForEach(model.accounts) { account in
                                ColorMenuLabel(title: accountTitle(account), token: model.accountColors[account.id])
                                    .tag(UUID?.some(account.id))
                            }
                        }

                        HStack(spacing: AppSpacing.s) {
                            Picker("Kategorie", selection: $model.draft.categoryID) {
                                Text("Ohne Kategorie").tag(UUID?.none)
                                ForEach(model.categoryOptions) { category in
                                    CategoryMenuLabel(category: category)
                                        .tag(UUID?.some(category.id))
                                }
                            }
                            Button {
                                createsCategory = true
                            } label: {
                                Image(systemName: "plus")
                            }
                            .buttonStyle(.borderless)
                            .help("Neue Kategorie anlegen")
                            .accessibilityLabel("Neue Kategorie anlegen")
                        }
                        if let suggested = model.suggestedCategory {
                            Label("Ohne Auswahl wird „\(suggested.name)“ zugeordnet (aus dem Händlernamen).", systemImage: "sparkles")
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                        }
                    }

                    DatePicker("Datum", selection: $model.draft.date, displayedComponents: .date)
                }

                if !model.tags.isEmpty {
                    Section("Tags") {
                        ForEach(model.tags) { tag in
                            Button {
                                model.toggleTag(tag.id)
                            } label: {
                                HStack {
                                    ColorDot(token: tag.colorToken.categoryToken)
                                    Text(tag.name)
                                    Spacer()
                                    if model.draft.tagIDs.contains(tag.id) {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            .accessibilityLabel(
                                model.draft.tagIDs.contains(tag.id)
                                    ? String(localized: "Tag \(tag.name) ausgewählt")
                                    : String(localized: "Tag \(tag.name) nicht ausgewählt")
                            )
                        }
                    }
                }

                Section {
                    TextField("Notiz (optional)", text: $model.draft.note, axis: .vertical)
                        .accessibilityLabel("Notiz")
                }
                .untitledSection()

                if let errorMessage = model.actionError {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.critical)
                }
            }
            .financeFormStyle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.success, trigger: saveCount)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern") {
                        Task {
                            if await model.save() {
                                saveCount += 1
                                onSaved()
                                dismiss()
                            }
                        }
                    }
                    .disabled(!model.canSave)
                }
            }
            .task {
                await model.load()
                #if os(iOS)
                if !model.isEditing { amountFocused = true }
                #endif
            }
            .sheet(isPresented: $createsCategory) {
                CategoryEditorSheet(
                    dependencies: dependencies,
                    editing: nil,
                    onSaved: {},
                    onCreated: { category in model.categoryCreated(category) }
                )
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 600)
        #endif
    }

    #if os(iOS)
    /// Währung des gewählten Kontos (beim Transfer: Quellkonto).
    private var amountCurrency: CurrencyCode? {
        let accountID = model.draft.kind == .transfer ? model.transferDraft.fromAccountID : model.draft.accountID
        return model.accounts.first { $0.id == accountID }?.currency
    }

    private var amountSign: String {
        switch model.draft.kind {
        case .expense: "−"
        case .income: "+"
        case .transfer: ""
        }
    }

    private var amountTint: Color {
        switch model.draft.kind {
        case .expense: .primary
        case .income: AppPalette.positive
        case .transfer: .primary
        }
    }

    private var amountHeroSection: some View {
        Section {
            VStack(spacing: AppSpacing.m) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if !amountSign.isEmpty {
                        Text(verbatim: amountSign)
                            .accessibilityHidden(true)
                    }
                    TextField("Betrag", text: $model.draft.amountText, prompt: Text(verbatim: DecimalInputField.display(0, locale: model.locale)))
                        .keyboardType(.decimalPad)
                        .focused($amountFocused)
                        .multilineTextAlignment(.center)
                        .fixedSize()
                        .accessibilityLabel("Betrag")
                    if let amountCurrency {
                        Text(verbatim: DecimalInputField.currencySymbol(amountCurrency))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .font(AppTypography.heroMetric.monospacedDigit())
                .foregroundStyle(amountTint)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { amountFocused = true }

                DecimalInputEcho(text: model.draft.amountText, locale: model.locale)

                Picker("Art", selection: $model.draft.kind) {
                    // Beim Bearbeiten bleibt es eine Einzelbuchung, ein
                    // Transfer wäre ein Paar aus zwei Buchungen.
                    ForEach(AddTransactionModel.EntryKind.allCases.filter { !model.isEditing || $0 != .transfer }) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Transaktionsart")
                .onChange(of: model.draft.kind) { model.dropUnavailableCategory() }
            }
            .padding(.vertical, AppSpacing.s)
        }
        .untitledSection()
    }
    #endif
}
