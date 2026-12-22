import SwiftUI

/// Account-Detail (Roadmap #136–138): Quelle, Sync-Status, Währung,
/// Netto-Bewegung und die letzten Transaktionen.
struct AccountDetailSheet: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasFxRateProvider & HasTransactionAnnotationRepository & HasTransactionRepository

    let account: Account
    let connectionName: String?
    let lastSync: Date?
    let dependencies: Dependencies
    /// Gesetzt = Konto ist löschbar (manuell angelegt). Führt die Löschung aus.
    let onDelete: (@MainActor () async -> Void)?
    /// iOS: als Folgeseite im Navigationsstapel statt als Sheet, wie alle
    /// Detailseiten auf dem iPhone (kein eigener Rahmen, kein „Fertig“).
    let isPushed: Bool

    @State private var model: AccountDetailModel
    @State private var showsEditor = false
    @State private var showsDeleteConfirmation = false

    init(
        account: Account,
        connectionName: String?,
        lastSync: Date?,
        dependencies: Dependencies,
        onDelete: (@MainActor () async -> Void)? = nil,
        isPushed: Bool = false
    ) {
        self.isPushed = isPushed
        self.account = account
        self.connectionName = connectionName
        self.lastSync = lastSync
        self.dependencies = dependencies
        self.onDelete = onDelete
        _model = State(initialValue: AccountDetailModel(account: account, dependencies: dependencies))
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    private var editPlacement: ToolbarItemPlacement {
        #if os(macOS)
        .cancellationAction
        #else
        .primaryAction
        #endif
    }

    var body: some View {
        container
        .sheet(isPresented: $showsEditor) {
            AccountEditorSheet(
                dependencies: dependencies,
                editing: model.account,
                transactionCount: model.transactionCount,
                onSaved: { Task { await model.load() } }
            )
        }
        .deletionDialog(
            "Konto und Transaktionen löschen?",
            message: Text("„\(model.account.name)“ wird mit \(model.transactionCount) Transaktionen und deren Belegen endgültig entfernt. Das lässt sich nicht rückgängig machen."),
            destructiveTitle: "Konto löschen",
            isPresented: $showsDeleteConfirmation
        ) {
            Task {
                await onDelete?()
                dismiss()
            }
        }
        .task { await model.load() }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 520)
        #endif
    }

    @ViewBuilder private var container: some View {
        #if os(iOS)
        if isPushed {
            detail
                .navigationTitle(model.account.name)
        } else {
            AdaptiveSheet(title: model.account.name) { detail }
        }
        #else
        AdaptiveSheet(title: model.account.name) { detail }
        #endif
    }

    private var detail: some View {
        Group {
            switch model.loadState {
            case .idle, .loading:
                LoadingStateView()
            case .failed(let errorMessage):
                ErrorStateView(message: errorMessage) {
                    Task { await model.load() }
                }
            case .loaded:
                content
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            // macOS-Sheets ohne NavigationStack zeigen nur Dialogleisten-
            // Placements; `.primaryAction` würde dort nicht gerendert.
            ToolbarItem(placement: editPlacement) {
                Button("Bearbeiten") { showsEditor = true }
                    .accessibilityLabel("Konto bearbeiten")
                    .help("Name, Typ oder Anfangsbestand ändern")
            }
            if !isPushed {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
    }

    private var content: some View {
        Form {
            #if os(iOS)
            // iPhone: Kopf wie auf allen Detailseiten – der aktuelle Stand
            // groß, darüber als leise Zeile, worum es geht.
            if let result = model.balanceResult {
                Section {
                    PlainDetailHero(
                        label: String(localized: "Aktueller Stand"),
                        amount: PrivacyAwareMoney.string(Money(amount: result.amount, currency: model.account.currency), privacy: privacyState),
                        amountTint: result.amount < 0 && !privacyState.hidesAmounts ? AppPalette.critical : .primary
                    )
                }
                .untitledSection()
            }
            #endif
            Section("Konto") {
                LabeledContent("Typ", value: model.account.type.displayName)
                // Ohne echte Kennung (z. B. Bargeld) keine interne Referenz
                // zeigen, wie in der Kontoliste.
                if model.account.hasExternalIdentifier {
                    LabeledContent("Kennung", value: model.account.presentationIdentifier)
                }
                LabeledContent("Währung", value: model.account.currency.rawValue)
                if let connectionName {
                    LabeledContent("Quelle", value: connectionName)
                }
                if let lastSync {
                    LabeledContent(
                        "Letzte Aktualisierung",
                        value: AppDateFormatter.relativeAge(lastSync)
                    )
                }
            }

            Section {
                if let result = model.balanceResult {
                    #if os(macOS)
                    // Wichtigster Wert der Seite: in Primärfarbe, nicht grau.
                    LabeledContent {
                        Text(PrivacyAwareMoney.signed(Money(amount: result.amount, currency: model.account.currency), privacy: privacyState))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                    } label: {
                        Text("Aktueller Stand")
                    }
                    .fontWeight(.semibold)
                    #endif
                    switch result.basis {
                    case .reported(let source):
                        // Derselbe Stand wie in der Kontenliste: Der von Bank
                        // oder Kontoauszug gemeldete Stand hat Vorrang.
                        if let asOf = LiquidityPresentation.asOfText(
                            basis: result.basis,
                            reportedAt: result.reportedAt,
                            convertedFrom: result.convertedFrom,
                            privacy: privacyState
                        ) {
                            LabeledContent(
                                source == .bank
                                    ? String(localized: "Von der Bank gemeldet")
                                    : String(localized: "Laut Kontoauszug"),
                                value: asOf
                            )
                        }
                    case .openingBalance:
                        if let opening = model.account.openingBalance {
                            LabeledContent(
                                "Anfangsbestand",
                                value: PrivacyAwareMoney.string(Money(amount: opening, currency: model.account.currency), privacy: privacyState)
                                    + (model.account.openingBalanceDate.map { " " + String(localized: "am \(AppDateFormatter.day($0))") } ?? "")
                            )
                        }
                    }
                }
                LabeledContent(
                    "Summe der Transaktionen",
                    value: PrivacyAwareMoney.signed(Money(amount: model.netMovement, currency: model.account.currency), privacy: privacyState)
                )
                LabeledContent("Transaktionen", value: "\(model.transactionCount)")
                if !model.foreignCurrencies.isEmpty {
                    LabeledContent(
                        "Fremdwährungen",
                        value: model.foreignCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
                    )
                }
            } header: {
                Text("Erfasste Transaktionen")
            } footer: {
                switch model.balanceResult?.basis {
                case nil:
                    Text("Kein aktueller Kontostand. Lege über „Bearbeiten“ einen Anfangsbestand fest.")
                case .reported:
                    Text("Stand = gemeldeter Stand plus spätere Transaktionen.")
                case .openingBalance:
                    Text("Stand = Anfangsbestand plus Transaktionen ab dem Stichtag.")
                }
            }

            if onDelete != nil {
                Section {
                    Button("Konto löschen …", role: .destructive) {
                        showsDeleteConfirmation = true
                    }
                    .accessibilityLabel("Konto \(model.account.name) mit allen Transaktionen löschen")
                    .accessibilityIdentifier("account-delete-manual")
                } footer: {
                    Text("Importierte Transaktionen lassen sich danach erneut importieren.")
                }
                .untitledSection()
            }

            Section("Letzte Transaktionen") {
                if model.transactions.isEmpty {
                    Text("Keine Transaktionen gefunden.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.transactions) { txn in
                        TransactionRowView(transaction: txn, category: model.category(for: txn))
                            .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .financeFormStyle()
    }

}
