import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBackupRestoreService & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasBudgetRepository & HasCategoryRepository & HasChangeTracker & HasCloudSyncCoordinator & HasConnectionRepository & HasEnableBankingCredentialStore & HasFxRateProvider & HasImportBatchRepository & HasImportProviders & HasMerchantRepository & HasNotificationScheduler & HasPreferences & HasRecurringCommitmentRepository & HasRuleRepository & HasSharedExpenseShareRepository & HasTagRepository & HasTransactionAnnotationRepository & HasTransactionAttachmentRepository & HasTransactionCollectionOverrideRepository & HasTransactionCollectionRepository & HasTransactionRepository & HasTransactionSplitRepository & HasUserDefaults & HasUndoService & HasWalletPaymentGate & HasWalletCaptureStore

    @AppStorage(AppearancePreference.defaultsKey) private var appearance = AppearancePreference.system.rawValue
    @State private var confirmsDeleteAll = false
    @AppStorage(AppDependencies.baseCurrencyDefaultsKey) private var baseCurrency = CurrencyCode.eur.rawValue
    let dependencies: Dependencies
    /// P1 UX: Echter Navigations-Link auf Konten & Verbindungen. Hosts mit
    /// eigener Navigation (z. B. Sidebar-Steuerung) übergeben einen
    /// Callback; ohne Callback fällt die Sektion auf einen internen
    /// `NavigationLink` zurück (iOS-Tab bzw. macOS-Settings-Fenster).
    var onShowAccounts: (() -> Void)?
    /// Plattform-Zusatz unter „Allgemein“, z. B. Updates (macOS).
    var updatesContent: AnyView?
    @State private var model: SettingsModel
    @Environment(PrivacyPresentationState.self) private var privacyState
    @State private var exportDocument: TransactionsCSVDocument?
    @State private var showsCSVExporter = false
    @State private var backupDocument: BackupPackageDocument?
    @State private var showsBackupExporter = false
    @State private var exportErrorMessage: String?
    /// Bestätigung nach erfolgreichem Speichern (Dateiname, kein Pfad).
    @State private var exportSuccessMessage: String?
    /// WP30 (§210): Große Exporte zeigen Fortschritt statt stiller Blockade.
    @State private var showsBackupImporter = false
    @State private var showsRestoreConfirmation = false
    /// Passwort-Dialog für ein geschütztes Backup (Export oder Öffnen).
    @State private var passwordRequest: BackupPasswordRequest?
    /// Das verschlüsselte Backup ist fertig; der Speichern-Dialog folgt,
    /// sobald der Passwort-Dialog geschlossen ist.
    @State private var exportsAfterPasswordSheet = false
    init(dependencies: Dependencies, onShowAccounts: (() -> Void)? = nil, updatesContent: AnyView? = nil) {
        self.dependencies = dependencies
        self.onShowAccounts = onShowAccounts
        self.updatesContent = updatesContent
        _model = State(initialValue: SettingsModel(dependencies: dependencies))
    }

    var body: some View {
        settingsLayout
        .workspaceNavigationTitle(String(localized: "Einstellungen"))
        #if !os(macOS)
        .workspaceHeading(String(localized: "Einstellungen"))
        #endif
        .workspaceCanvas()
        .task { await model.loadFXRates() }
        .task { await model.loadCashAccounts() }
        .task { await dependencies.cloudSyncCoordinator.configure(with: dependencies) }
        .fileImporter(isPresented: $showsBackupImporter, allowedContentTypes: [.init(exportedAs: "de.klabautter.ftbackup")]) { result in
            switch result {
            case .success(let url):
                Task {
                    await model.prepareRestore(from: url)
                    if let locked = model.lockedRestore {
                        passwordRequest = .restore(fileName: locked.fileName)
                    } else {
                        showsRestoreConfirmation = model.preparedRestore != nil
                    }
                }
            case .failure(let error): exportErrorMessage = error.localizedDescription
            }
        }
        .sheet(item: $passwordRequest, onDismiss: {
            // Erst jetzt: Ein Dateidialog oder Hinweis über einem Sheet, das
            // sich gerade schließt, erscheint auf macOS nicht.
            if exportsAfterPasswordSheet {
                exportsAfterPasswordSheet = false
                showsBackupExporter = backupDocument != nil
            }
            // Ohne Passwort geschlossen: das wartende Backup verwerfen.
            model.cancelLockedRestore()
            showsRestoreConfirmation = model.preparedRestore != nil
        }) { request in
            BackupPasswordSheet(
                request: request,
                errorMessage: model.restorePasswordError,
                onExport: { password, includeAttachments in
                    exportSuccessMessage = nil
                    backupDocument = await model.prepareBackupExport(
                        includeAttachments: includeAttachments, password: password
                    )
                    exportsAfterPasswordSheet = backupDocument != nil
                    passwordRequest = nil
                },
                onUnlock: { password in
                    if await model.unlockRestore(password: password) {
                        passwordRequest = nil
                    } else if model.lockedRestore == nil {
                        // Kein Passwortfehler: die Meldung steht im Abschnitt „Daten".
                        passwordRequest = nil
                    }
                }
            )
        }
        .alert("Daten durch Backup ersetzen?", isPresented: $showsRestoreConfirmation) {
            Button("Abbrechen", role: .cancel) { model.cancelRestore() }
            Button("Wiederherstellen", role: .destructive) { Task { await model.confirmRestore() } }
        } message: {
            Text("\(model.preparedRestore?.summary ?? "")\nAlle bestehenden Daten werden ersetzt. Zuvor wird eine vollständige Sicherheitskopie gespeichert. Bankverbindungen benötigen gegebenenfalls eine neue Anmeldung.")
        }
        .fileExporter(
            isPresented: $showsCSVExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: CSVExportService.defaultFileName()
        ) { result in
            switch result {
            case .success(let url):
                exportErrorMessage = nil
                exportSuccessMessage = String(localized: "Export gespeichert: \(url.lastPathComponent)")
            case .failure(let error):
                exportSuccessMessage = nil
                exportErrorMessage = String(localized: "Export fehlgeschlagen: \(error.localizedDescription)")
            }
        }
        .fileExporter(
            isPresented: $showsBackupExporter,
            document: backupDocument,
            contentType: UTType(exportedAs: "de.klabautter.ftbackup"),
            defaultFilename: "FinanceTracker-Backup-\(Date().formatted(.iso8601.year().month().day()))"
        ) { result in
            switch result {
            case .success(let url):
                exportErrorMessage = nil
                exportSuccessMessage = String(localized: "Backup gespeichert: \(url.lastPathComponent)")
            case .failure(let error):
                exportSuccessMessage = nil
                exportErrorMessage = String(localized: "Backup-Export fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    @ViewBuilder
    private var settingsLayout: some View {
        #if os(macOS)
        // Mac-typisch: Reiter oben im Einstellungsfenster statt einer
        // langen Seite.
        TabView {
            settingsTab { generalSections }
                .tabItem { Label("Allgemein", systemImage: "gearshape") }
            settingsTab { privacySections }
                .tabItem { Label("Datenschutz", systemImage: "hand.raised") }
            settingsTab { accountSections }
                .tabItem { Label("Konten", systemImage: "building.columns") }
            settingsTab { dataSections }
                .tabItem { Label("Daten", systemImage: "externaldrive") }
        }
        #else
        Form { settingsSections }
            .financeFormStyle()
            .contentMargins(.top, 8, for: .scrollContent)
            .listSectionSpacing(12)
        #endif
    }

    #if os(macOS)
    private func settingsTab<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.l, content: content)
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(AppSpacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    #endif

    /// Auswahl in einer Einstellungszeile. macOS: Beschriftung links, Auswahl
    /// rechtsbündig, wie Schalter und Werte der übrigen Zeilen. Ohne `Form`
    /// stünde die Auswahl sonst direkt hinter der Beschriftung.
    @ViewBuilder
    private func settingsPickerRow<PickerView: View>(
        _ title: String,
        @ViewBuilder picker: () -> PickerView
    ) -> some View {
        #if os(macOS)
        HStack(spacing: AppSpacing.m) {
            Text(title)
            Spacer(minLength: AppSpacing.m)
            picker()
                .labelsHidden()
                .fixedSize()
        }
        #else
        picker()
        #endif
    }

    /// Ausführliche Erklärungen nur auf dem Mac; das iPhone sagt es kurz.
    private static var showsLongExplanations: Bool {
        #if os(iOS)
        false
        #else
        true
        #endif
    }

    private var settingsSections: some View {
        Group {
            generalSections
            privacySections
            accountSections
            dataSections
        }
    }

    @ViewBuilder
    private var generalSections: some View {
            settingsSection(String(localized: "Allgemein", comment: "Settings-Sektion: allgemeine Angaben")) {
                settingsPickerRow(String(localized: "Basiswährung")) {
                    Picker("Basiswährung", selection: $baseCurrency) {
                        ForEach(AppDependencies.selectableBaseCurrencies, id: \.self) { code in
                            Text(code.rawValue).tag(code.rawValue)
                        }
                    }
                    .accessibilityIdentifier("settings-base-currency")
                }
                if baseCurrency != model.baseCurrency.rawValue {
                    Text("Summen, Budgets und Prognose rechnen ab dem nächsten Start der App in \(baseCurrency). Konten behalten ihre Währung.")
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(AppPalette.warning)
                }
                HStack {
                    Text("Version")
                    Spacer()
                    Text(appVersion).foregroundStyle(.secondary)
                }
                settingsPickerRow(String(localized: "Erscheinungsbild")) {
                    Picker("Erscheinungsbild", selection: $appearance) {
                        ForEach(AppearancePreference.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                    .onChange(of: appearance) { _, raw in
                        (AppearancePreference(rawValue: raw) ?? .system).apply()
                    }
                    .accessibilityIdentifier("settings-appearance")
                }
            }

            if let updatesContent {
                settingsSection(String(localized: "Updates", comment: "Settings-Sektion: App-Updates")) {
                    updatesContent
                }
            }

            settingsSection(String(localized: "Wechselkurse", comment: "Settings-Sektion: Wechselkurse")) {
                FXRateStatusView(snapshot: model.fxSnapshot, isLoading: model.fxIsLoading, detailed: Self.showsLongExplanations)
                Button {
                    Task { await model.refreshFXRates() }
                } label: {
                    Label("Kurse aktualisieren", systemImage: "arrow.clockwise")
                }
                .disabled(model.fxIsLoading)
                .accessibilityLabel("Wechselkurse jetzt aktualisieren")
            }

    }

    @ViewBuilder
    private var privacySections: some View {
            settingsSection(String(localized: "Datenschutz", comment: "Settings-Sektion: Datenschutz")) {
                Toggle(isOn: Binding(
                    get: { privacyState.hidesAmounts },
                    set: { privacyState.hidesAmounts = $0 }
                )) {
                    Label("Beträge verbergen", systemImage: privacyState.hidesAmounts ? "eye.slash" : "eye")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Beträge in der gesamten App verbergen oder anzeigen")
            }

            mitteilungenSection
    }

    @ViewBuilder
    private var accountSections: some View {
            @Bindable var model = model
            settingsSection(String(localized: "Bargeld", comment: "Settings-Sektion: Bargeld-Automatik")) {
                settingsPickerRow(String(localized: "Abhebungen gutschreiben")) {
                    Picker("Abhebungen gutschreiben", selection: $model.cashWithdrawalTargetAccountID) {
                        Text("Aus").tag(UUID?.none)
                        ForEach(model.cashAccounts) { account in
                            ColorMenuLabel(title: account.name, token: model.accountColors[account.id]).tag(UUID?.some(account.id))
                        }
                    }
                    .disabled(model.cashAccounts.isEmpty)
                    .accessibilityLabel("Bargeldkonto für automatische Abhebungen")
                }
                (model.cashAccounts.isEmpty
                    ? Text("Lege unter Konten ein Bargeldkonto an, dann kann die App Abhebungen am Geldautomaten automatisch als Umbuchung dorthin erfassen.")
                    : Text("Gilt für Abhebungen aus Bank-Sync und Datei-Import."))
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
            }

            settingsSection(String(localized: "Datenquellen", comment: "Settings-Sektion: Datenquellen")) {
                // P1 UX: Echter Navigations-Link auf Konten & Verbindungen
                // statt reiner Label-Sektion.
                if let onShowAccounts {
                    Button(action: onShowAccounts) {
                        HStack {
                            Label("Konten", systemImage: "building.columns")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(AppTypography.metadata)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Konten und Verbindungen öffnen")
                    .accessibilityIdentifier("settings-show-accounts")
                } else {
                    NavigationLink {
                        AccountsView(dependencies: dependencies, pendingRoute: .constant(nil))
                    } label: {
                        #if os(macOS)
                        // Ganze Zeile mit Pfeil statt eines kleinen Knopfs,
                        // dem man das Ziel nicht ansieht.
                        HStack {
                            Label("Konten und Verbindungen", systemImage: "building.columns")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(AppTypography.metadata)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        #else
                        Label("Konten", systemImage: "building.columns")
                        #endif
                    }
                    #if os(macOS)
                    .buttonStyle(.plain)
                    #endif
                    .accessibilityLabel("Konten und Verbindungen öffnen")
                    .accessibilityIdentifier("settings-show-accounts")
                }
                Toggle(isOn: $model.automaticBankSyncEnabled) {
                    Text("Banken automatisch abrufen")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                    .accessibilityLabel("Verbundene Banken automatisch abrufen")
                    .accessibilityIdentifier("settings-automatic-bank-sync")
                #if os(macOS)
                Text("Beim Öffnen der App und danach etwa alle sechs Stunden, solange sie läuft.")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
                #endif
            }

            #if os(iOS)
            settingsSection(String(localized: "Kurzbefehle", comment: "Settings-Sektion: Kartenzahlungen aus Kurzbefehlen")) {
                NavigationLink {
                    WalletCaptureView(dependencies: dependencies)
                } label: {
                    Label("Apple Pay", systemImage: "wave.3.right")
                }
                .accessibilityIdentifier("settings-show-wallet-capture")
            }

            // iPhone: Kategorien sind Einrichtung, kein täglicher Weg; der
            // Plan-Tab bleibt für Budgets und Termine.
            settingsSection(String(localized: "Ordnung", comment: "Settings-Sektion: Kategorien und Regeln")) {
                NavigationLink {
                    CategoriesView(dependencies: dependencies)
                } label: {
                    Label("Kategorien & Regeln", systemImage: "tag")
                }
                .accessibilityIdentifier("settings-show-categories")
            }
            #endif
    }

    @ViewBuilder
    private var dataSections: some View {
            iCloudSyncSection

            settingsSection(String(localized: "Daten & Export", comment: "Settings-Sektion: Daten und Export")) {
                Menu {
                    Button("Transaktionen als CSV exportieren", systemImage: "square.and.arrow.up") {
                    Task {
                        exportSuccessMessage = nil
                        exportDocument = await model.prepareCSVExport()
                        showsCSVExporter = exportDocument != nil
                    }
                }
                    .disabled(model.isBusyWithData)
                .accessibilityLabel("Alle Transaktionen als CSV-Datei exportieren")
                    Button("Vollständiges Backup exportieren", systemImage: "archivebox") {
                    Task {
                        exportSuccessMessage = nil
                        backupDocument = await model.prepareBackupExport()
                        showsBackupExporter = backupDocument != nil
                    }
                }
                    .disabled(model.isBusyWithData)
                    Button("Datenbackup ohne Belege exportieren", systemImage: "archivebox") {
                    Task {
                        exportSuccessMessage = nil
                        backupDocument = await model.prepareBackupExport(includeAttachments: false)
                        showsBackupExporter = backupDocument != nil
                    }
                }
                    .disabled(model.isBusyWithData)
                    Button("Backup mit Passwort exportieren …", systemImage: "lock") {
                        passwordRequest = .export
                    }
                    .disabled(model.isBusyWithData)
                } label: {
                    Label("Daten exportieren", systemImage: "square.and.arrow.up")
                }
                .disabled(model.isBusyWithData)
                Text(Self.showsLongExplanations ? String(localized: "Ohne Belege ist das Backup kleiner, Belegdateien fehlen dann nach einer Wiederherstellung. Ein Backup enthält alle Transaktionen und Kontokennungen; mit Passwort ist es verschlüsselt.") : String(localized: "Nur Backups mit Passwort sind verschlüsselt."))
                    .font(AppTypography.sectionSubtitle).foregroundStyle(.secondary)
                Button("Backup wiederherstellen …", systemImage: "arrow.counterclockwise") {
                    showsBackupImporter = true
                }
                .disabled(model.isBusyWithData || dependencies.backupRestoreService == nil)
                .accessibilityLabel("Backup-Datei auswählen und vor der Wiederherstellung prüfen")
                if model.isBusyWithData {
                    ProgressView(model.isRestoring ? String(localized: "Backup wird verarbeitet …") : String(localized: "Export wird erstellt …"))
                }
                if let message = model.dataMessage {
                    Text(message).font(AppTypography.sectionSubtitle).textSelection(.enabled)
                    #if os(macOS)
                    if let safetyURL = model.lastSafetyBackupURL {
                        Button("Sicherheitskopie im Finder zeigen") {
                            NSWorkspace.shared.activateFileViewerSelecting([safetyURL])
                        }
                        .controlSize(.small)
                    }
                    #endif
                }

                if let exportSuccessMessage {
                    Label(exportSuccessMessage, systemImage: "checkmark.circle")
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(AppPalette.positive)
                        .accessibilityIdentifier("settings-export-success")
                }

                if let exportErrorMessage {
                    Label(exportErrorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.critical)
                }

                Button(role: .destructive) {
                    confirmsDeleteAll = true
                } label: {
                    Label("Alle Daten löschen …", systemImage: "trash")
                        .foregroundStyle(AppPalette.critical)
                }
                .disabled(model.isBusyWithData)
                .accessibilityIdentifier("settings-delete-all")
                .deletionDialog(
                    "Alle Daten löschen?",
                    message: Text("Konten, Transaktionen, Kategorien, Budgets und Belege werden von diesem Gerät entfernt. Vorher speichert die App automatisch eine vollständige Sicherheitskopie, aus der du alles wiederherstellen kannst. Der Bank-Schlüssel bleibt im Schlüsselbund."),
                    destructiveTitle: "Sicherheitskopie speichern und alles löschen",
                    isPresented: $confirmsDeleteAll
                ) {
                    Task { await model.deleteAllData() }
                }

                // Privacy Mode ist UI-Presentation: Exporte enthalten immer
                // die echten Daten, die UI muss das erklären.
                if privacyState.hidesAmounts {
                    Label(PrivacyAwareMoney.exportContainsRealAmountsHint, systemImage: "info.circle")
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(.secondary)
                }
            }

    }

    @ViewBuilder
    private var iCloudSyncSection: some View {
        let coordinator = dependencies.cloudSyncCoordinator
        settingsSection(String(localized: "iCloud-Sync", comment: "Settings-Sektion: Ende-zu-Ende-verschlüsselter iCloud-Sync")) {
            Toggle(isOn: Binding(
                get: { coordinator.isEnabled },
                set: { newValue in
                    Task { await coordinator.setEnabled(newValue, dependencies: dependencies) }
                }
            )) {
                Label("iCloud-Sync (Ende-zu-Ende-verschlüsselt)", systemImage: "lock.icloud")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("iCloud-Sync (Ende-zu-Ende-verschlüsselt)")
            .accessibilityIdentifier("settings-icloud-sync-toggle")

            Text(Self.showsLongExplanations ? String(localized: "Hält Mac und iPhone über deinen privaten iCloud-Speicher synchron. Alle Transaktionen und Belege werden vor dem Senden auf dem Gerät mit AES-256-GCM verschlüsselt; der Schlüssel liegt ausschließlich in deinem iCloud-Schlüsselbund.") : String(localized: "Hält Mac und iPhone verschlüsselt synchron."))
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(.secondary)

            if coordinator.isEnabled {
                Toggle(isOn: Binding(
                    get: { coordinator.syncBankCredentialsEnabled },
                    set: { newValue in
                        Task { await coordinator.setSyncBankCredentialsEnabled(newValue, dependencies: dependencies) }
                    }
                )) {
                    Label("Enable-Banking-Schlüssel über iCloud-Schlüsselbund teilen", systemImage: "key.icloud")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Enable-Banking-Schlüssel über iCloud-Schlüsselbund teilen")
                .accessibilityIdentifier("settings-icloud-bank-credentials-toggle")

                iCloudSyncStatusRow(status: coordinator.status)

                Button {
                    Task { await coordinator.syncNow(dependencies: dependencies) }
                } label: {
                    Label("Jetzt synchronisieren", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(coordinator.status == .syncing)
                .accessibilityIdentifier("settings-icloud-sync-now")
            }
        }
    }

    @ViewBuilder
    private func iCloudSyncStatusRow(status: CloudSyncStatus) -> some View {
        switch status {
        case .disabled:
            EmptyView()
        case .syncing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Synchronisiere verschlüsselt …")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
            }
        case .idle(let lastSyncedAt):
            if let lastSyncedAt {
                Label(
                    String(localized: "Zuletzt synchronisiert: \(lastSyncedAt.formatted(date: .abbreviated, time: .shortened))"),
                    systemImage: "checkmark.icloud"
                )
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(AppPalette.positive)
            } else {
                Label("Bereit für den ersten Abgleich", systemImage: "icloud")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
            }
        case .unavailable(let reason):
            Label(reason, systemImage: "icloud.slash")
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(AppPalette.warning)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.icloud")
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(AppPalette.critical)
        }
    }

    @ViewBuilder
    private var mitteilungenSection: some View {
            settingsSection(String(localized: "Mitteilungen", comment: "Settings-Sektion: Mitteilungen")) {
                Toggle(isOn: Binding(
                    get: { model.notificationsEnabled },
                    set: { newValue in Task { await model.setNotificationsEnabled(newValue) } }
                )) {
                    Label("Mitteilungen", systemImage: model.notificationsEnabled ? "bell.fill" : "bell")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.isUpdatingNotifications)
                .accessibilityLabel("Lokale Mitteilungen aktivieren oder deaktivieren")
                .accessibilityIdentifier("notifications-opt-in-toggle")

                if model.isUpdatingNotifications {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Mitteilungen werden eingerichtet …")
                            .font(AppTypography.sectionSubtitle)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Mitteilungen werden eingerichtet")
                }

                #if os(macOS)
                Text("Erhalte Hinweise zu Budgets, fälligen Zahlungen und Bankverbindungen.")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(.secondary)
                #endif

                if model.notificationsEnabled {
                    Button {
                        Task { await model.refreshLocalNotifications() }
                    } label: {
                        Label("Hinweise jetzt aktualisieren", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isUpdatingNotifications)
                    .accessibilityLabel("Hinweise aus lokalen Daten aktualisieren")
                }

                if let notificationMessage = model.notificationMessage {
                    Label(notificationMessage, systemImage: "info.circle")
                        .font(AppTypography.sectionSubtitle)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Hinweis zu Mitteilungen: \(notificationMessage)")
                }
            }

    }

    @ViewBuilder
    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Text(title).font(AppTypography.sectionTitle)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, AppSpacing.xs)
            VStack(alignment: .leading, spacing: AppSpacing.m, content: content)
                .financeCard(padding: AppSpacing.l)
        }
        #else
        Section(title, content: content)
        #endif
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(version) (\(build))"
    }
}

#if DEBUG
#Preview("Einstellungen") {
    NavigationStack {
        SettingsView(dependencies: PreviewDependencies.dependencies())
    }
    .environment(PrivacyPresentationState())
}
#endif
