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
    /// Optional: Konto manuell anlegen (Bargeld, Konto ohne Anbindung).
    /// Der Aufrufer öffnet den Editor und schließt diesen Dialog.
    var onManualAccount: (() -> Void)? = nil
    /// Eine von außen gekommene Datei (aufs Fenster oder Dock-Symbol
    /// gezogen): Der Dialog beginnt dann direkt im Import mit dieser Datei.
    var initialImportFile: URL? = nil

    @State private var path: [AddDataSourceRoute] = []
    /// Ohne Callback des Aufrufers öffnet der Dialog den Konto-Editor selbst,
    /// so gibt es „Konto manuell anlegen“ von überall (Übersicht,
    /// Transaktionen, Sammlungen), nicht nur unter Konten.
    @State private var showsAccountEditor = false
    @State private var openedInitialImport = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    // iOS nennt den Dialog bereits in der Leiste.
                    #if os(macOS)
                    PageHeader(String(localized: "Daten hinzufügen"))
                    #endif
                    Button {
                        path.append(.bank)
                    } label: {
                        sourceRow(title: "Bankkonto verbinden", subtitle: "Konten und Transaktionen synchronisieren", systemImage: "building.columns")
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("data-source-bank")
                    Button {
                        path.append(.fileImport)
                    } label: {
                        sourceRow(title: "Datei importieren", subtitle: "CSV, Excel oder PDF-Kontoauszug von Bank, Karte oder Broker", systemImage: "doc.badge.arrow.up")
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("data-source-file")
                    do {
                        Button {
                            if let onManualAccount {
                                onManualAccount()
                            } else {
                                showsAccountEditor = true
                            }
                        } label: {
                            sourceRow(title: "Konto manuell anlegen", subtitle: "Bargeld oder ein Konto ohne Bankanbindung. Transaktionen trägst du selbst ein", systemImage: "wallet.pass")
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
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
            .task {
                // Nur einmal: „Zurück" führt danach zur Auswahl wie sonst.
                if initialImportFile != nil, path.isEmpty, !openedInitialImport {
                    openedInitialImport = true
                    path = [.fileImport]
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

    private func sourceRow(title: LocalizedStringKey, subtitle: LocalizedStringKey, systemImage: String) -> some View {
        HStack(spacing: AppSpacing.m) {
            #if os(iOS)
            // iPhone: Symbol ohne Kachel, wie in den Einstellungen.
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 30)
                .accessibilityHidden(true)
            #else
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: AppRadius.medium))
                .accessibilityHidden(true)
            #endif
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                Text(title)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        #if os(iOS)
        .padding(.vertical, AppSpacing.m)
        #else
        .padding(Self.rowPadding)
        #endif
        .appSurface(.groupedContent)
        .contentShape(Rectangle())
    }

    #if os(macOS)
    private static let rowSpacing = AppSpacing.xl
    private static let pagePadding = AppSpacing.xl
    private static let rowPadding = AppSpacing.xl
    #else
    private static let rowSpacing = AppSpacing.m
    private static let pagePadding = AppLayout.pageHorizontalPadding
    private static let rowPadding = AppLayout.cardPadding
    #endif
}
