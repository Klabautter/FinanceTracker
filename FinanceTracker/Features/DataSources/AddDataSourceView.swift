import SwiftUI

enum AddDataSourceRoute: Hashable {
    case bank
    case fileImport
}

struct AddDataSourceView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionRepository & HasUserDefaults & HasUndoService

    let dependencies: Dependencies
    let onDismiss: () -> Void
    /// Optional: Konto selbst anlegen (Bargeld, Konto ohne Anbindung).
    /// Der Aufrufer öffnet den Editor und schließt diesen Dialog.
    let onManualAccount: (() -> Void)?
    /// Eine von außen gekommene Datei (aufs Fenster oder Dock-Symbol
    /// gezogen): Der Dialog beginnt dann direkt im Import mit dieser Datei.
    let initialImportFile: URL?

    @State private var path: [AddDataSourceRoute]
    /// Ohne Callback des Aufrufers öffnet der Dialog den Konto-Editor selbst,
    /// so gibt es „Konto selbst anlegen“ von überall (Übersicht,
    /// Transaktionen, Sammlungen), nicht nur unter Konten.
    @State private var showsAccountEditor = false

    /// `initialRoute` überspringt die Auswahl, wenn sie schon getroffen ist;
    /// „Zurück“ führt danach zur Auswahl wie sonst.
    init(
        dependencies: Dependencies,
        initialRoute: AddDataSourceRoute? = nil,
        onDismiss: @escaping () -> Void,
        onManualAccount: (() -> Void)? = nil,
        initialImportFile: URL? = nil
    ) {
        self.dependencies = dependencies
        self.onDismiss = onDismiss
        self.onManualAccount = onManualAccount
        self.initialImportFile = initialImportFile
        let route = initialImportFile == nil ? initialRoute : .fileImport
        _path = State(initialValue: route.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    // iOS nennt den Dialog bereits in der Leiste.
                    #if os(macOS)
                    PageHeader(String(localized: "Daten hinzufügen"))
                    #endif
                    DataSourceChoices { choice in
                        switch choice {
                        case .bank:
                            path.append(.bank)
                        case .fileImport:
                            path.append(.fileImport)
                        case .manualAccount:
                            if let onManualAccount {
                                onManualAccount()
                            } else {
                                showsAccountEditor = true
                            }
                        }
                    }
                }
                .padding(Self.pagePadding)
            }
            .workspaceCanvas()
            // macOS zeigt den Stack-Titel als zweite Überschrift direkt über
            // dem Seitenkopf „Daten hinzufügen": dort bleibt er leer.
            #if os(iOS)
            .navigationTitle("Daten hinzufügen")
            .navigationBarTitleDisplayMode(.inline)
            #else
            .navigationTitle("")
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCancelButton { onDismiss() }
                }
            }
            .sheet(isPresented: $showsAccountEditor) {
                AccountEditorSheet(
                    dependencies: dependencies,
                    editing: nil,
                    transactionCount: 0,
                    onSaved: { onDismiss() }
                )
            }
            .navigationDestination(for: AddDataSourceRoute.self) { route in
                switch route {
                case .bank:
                    BankConnectView(dependencies: dependencies, onDone: { onDismiss() })
                        // iOS zeigt bereits den Zurück-Pfeil des Stacks.
                        #if os(macOS)
                        .toolbar {
                            ToolbarItem(placement: .navigation) {
                                Button("Zurück") { path.removeLast() }
                            }
                        }
                        #endif
                case .fileImport:
                    ImportView(dependencies: dependencies, initialFile: initialImportFile)
                        .toolbar {
                            #if os(macOS)
                            ToolbarItem(placement: .navigation) {
                                Button("Zurück") { path.removeLast() }
                            }
                            #endif
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Schließen") { onDismiss() }
                                    .accessibilityIdentifier("import-close")
                            }
                        }
                }
            }
        }
    }

    #if os(macOS)
    private static let rowSpacing = AppSpacing.xl
    private static let pagePadding = AppSpacing.xl
    #else
    private static let rowSpacing = AppSpacing.m
    private static let pagePadding = AppLayout.pageHorizontalPadding
    #endif
}
