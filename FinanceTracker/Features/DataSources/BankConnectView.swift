import SwiftUI
import UniformTypeIdentifiers

/// Bank-Verbindungs-Flow über Enable Banking (eigene Production-Konten
/// oder Sandbox). Weitere Anbieter lassen sich über `BankDataProvider` anbinden.
struct BankConnectView: View {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    let dependencies: Dependencies
    let onDone: () -> Void
    /// Direkt mit der neuen Freigabe für diese Verbindung starten.
    var renewal: (connection: Connection, purpose: BankConnectModel.RenewalPurpose)?

    @State private var model: BankConnectModel
    @State private var revealsPrivateKey = false
    @State private var confirmsCredentialDeletion = false
    @State private var importsKeyFile = false
    @State private var copiedValue: String?
    @State private var connectionPendingDisconnect: Connection?
    @FocusState private var searchFocused: Bool

    init(
        dependencies: Dependencies,
        renewal: (connection: Connection, purpose: BankConnectModel.RenewalPurpose)? = nil,
        onDone: @escaping () -> Void
    ) {
        self.dependencies = dependencies
        self.renewal = renewal
        self.onDone = onDone
        // Nur künstliche Empty-/Storage-Error-Zustände verwenden leere
        // Credentials. Normale UI-/Visual-QA-Läufe prüfen bewusst die lokal
        // konfigurierte Enable-Banking-Mock-Verbindung.
        if AppLaunchEnvironment.live.requiresIsolatedStore {
            _model = State(initialValue: BankConnectModel(
                dependencies: dependencies,
                enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(
                    applicationID: nil,
                    privateKeyPEM: nil
                )
            ))
        } else {
            _model = State(initialValue: BankConnectModel(dependencies: dependencies))
        }
    }

    var body: some View {
        content
            #if os(iOS)
            .navigationTitle(headerText?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .background(AppPalette.canvas.ignoresSafeArea())
            .onReceive(NotificationCenter.default.publisher(for: .financeTrackerOpenURL)) { notification in
                guard let url = notification.object as? URL else { return }
                Task { await model.handleIncomingURL(url) }
            }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let header = headerText {
                #if os(iOS)
                // Der Titel steht in der Navigationsleiste; hier nur der
                // erklärende Satz, auf derselben Arbeitsfläche wie der Inhalt.
                if let subtitle = header.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, AppLayout.pageHorizontalPadding)
                        .padding(.vertical, AppSpacing.xs)
                }
                #else
                PageHeader(header.title, subtitle: header.subtitle)
                    .padding(.horizontal, AppSpacing.xl)
                    .padding(.top, AppSpacing.m)
                    .padding(.bottom, AppSpacing.xs)
                #endif
            }
            Group {
                switch model.phase {
            case .credentials:
                if model.isLoadingStoredCredentials {
                    VStack(spacing: AppSpacing.l) {
                        ProgressView()
                        Text("Zugangsdaten werden geladen …")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Fragt macOS nach dem Schlüsselbund, wähle „Immer erlauben“.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    credentialsForm
                }
            case .connecting:
                VStack(spacing: AppSpacing.l) {
                    ProgressView()
                    Text("Verbindung wird vorbereitet …")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .checking:
                VStack(spacing: AppSpacing.l) {
                    ProgressView()
                    Text("Verbindung wird geprüft …")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .institutions:
                institutionsList
            case .codeExchange(let authorizationID, let institutionName, let authURL):
                codeExchange(authorizationID: authorizationID, institutionName: institutionName, authURL: authURL)
            case .success(let accountsCreated):
                successSummary(accountsCreated: accountsCreated)
            case .noAccounts(let institutionName):
                noAccountsView(institutionName: institutionName)
            case .failed(let message, _):
                failedView(message)
            }
            }
        }
        .onAppear {
            if let renewal {
                // Gleich zur Freigabe; die Zugangsdaten liegen bereits vor.
                Task {
                    await model.loadConnections()
                    switch renewal.purpose {
                    case .reauthorize: await model.reauthorize(renewal.connection)
                    case .olderTransactions: await model.requestOlderTransactions(for: renewal.connection)
                    }
                }
            } else {
                Task { await model.loadStoredCredentialsIfNeeded() }
                Task { await model.loadConnections() }
            }
        }
        .onChange(of: model.phase) { _, phase in
            if phase != .credentials {
                revealsPrivateKey = false
            }
        }
        .deletionDialog(
            "Enable-Banking-Zugang für alle Banken entfernen?",
            message: Text(credentialDeletionMessage),
            destructiveTitle: "Für alle Banken entfernen",
            isPresented: $confirmsCredentialDeletion
        ) {
            revealsPrivateKey = false
            model.deleteCredentials()
        }
        .deletionDialog(
            "Verbindung trennen?",
            pending: $connectionPendingDisconnect,
            destructiveTitle: { connection in "\(connection.displayName) trennen" },
            message: { _ in Text("Konten und Transaktionen bleiben erhalten, werden aber nicht mehr abgerufen.") }
        ) { connection in
            Task { await model.disconnect(connection) }
        }
    }

    private var credentialDeletionMessage: String {
        let banks = model.banksUsingCredentials
        let affected = banks.isEmpty
            ? String(localized: "Danach kann die App keine Transaktionen mehr abrufen")
            : String(localized: "Danach kann die App bei keiner Bank mehr Transaktionen abrufen (\(ListFormatter.localizedString(byJoining: banks)))")
        return String(localized: "Der Schlüssel deiner Enable-Banking-Anwendung wird von diesem Mac entfernt. \(affected), bis du ihn erneut lädst. Konten und Transaktionen bleiben erhalten.")
    }

    // MARK: - Consent-Health (P1, PSD2 read-only)

    /// Überschrift je Schritt; die Erfolgsseite trägt ihre eigene.
    private var headerText: (title: String, subtitle: String?)? {
        switch model.phase {
        case .credentials where model.isLoadingStoredCredentials:
            (String(localized: "Bankkonto verbinden"), String(localized: "Einmalig: deine eigene Enable-Banking-Anwendung einrichten."))
        case .credentials:
            (String(localized: "Bankkonto verbinden"), String(localized: "Einmalig: deine eigene Enable-Banking-Anwendung einrichten."))
        case .institutions:
            (String(localized: "Bankkonto verbinden"), String(localized: "Wähle deine Bank."))
        case .connecting, .checking, .failed:
            (String(localized: "Bankkonto verbinden"), nil)
        case .codeExchange(_, let institutionName, _):
            model.renewalPurpose == .reauthorize
                ? (String(localized: "\(institutionName) neu autorisieren"), String(localized: "Verlängert den Lesezugriff auf die volle Dauer, die deine Bank erlaubt."))
                : (String(localized: "\(institutionName) freigeben"), String(localized: "Melde dich bei deiner Bank an und gib den Lesezugriff frei."))
        case .success, .noAccounts:
            nil
        }
    }

    /// Banner (T-10d) + Pro-Connection-Zeile („Zuletzt synchronisiert /
    /// läuft ab am / Jetzt erneuern“) + 3-Wege-Fehler. Loading/Error/Empty
    /// werden explizit behandelt; keine Business-Logik in der View.
    @ViewBuilder
    private var consentHealthSection: some View {
        if model.isLoadingConnections {
            Section {
                HStack(spacing: AppSpacing.s) {
                    ProgressView().controlSize(.small)
                    Text("Bankverbindungen werden geladen …")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Bankverbindungen werden geladen")
            }
            .untitledSection()
        } else if let error = model.connectionsLoadState.failureMessage {
            Section {
                HStack(spacing: AppSpacing.s) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppPalette.warning)
                    Spacer()
                    Button("Erneut versuchen") {
                        Task { await model.loadConnections() }
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Bankverbindungen erneut laden")
                }
            }
            .untitledSection()
        } else if !model.connections.isEmpty {
            if let actionError = model.connectionsActionError {
                Section {
                    Label(actionError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppPalette.warning)
                }
                .untitledSection()
            }
            Section {
                if model.showsConsentBanner, let banner = model.consentBannerMessage {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Freigabe läuft bald ab").fontWeight(.semibold)
                            Text(banner).font(AppTypography.metadata)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(AppPalette.warning)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("consent-expiry-banner")
                }
                ForEach(model.connections) { connection in
                    consentRow(for: connection)
                }
            } header: {
                Text("Deine Bankverbindungen")
            } footer: {
                if let notice = model.lastSyncNotice {
                    Text(notice)
                        .accessibilityLabel("Abruf: \(notice)")
                }
            }
        }
    }

    private func consentRow(for connection: Connection) -> some View {
        let needsReconnect = model.needsReconnect(connection)
        let issue = model.syncIssue(for: connection)
        let issueMessage = model.syncIssueMessage(for: connection)
        let lastSync = connection.lastSuccessfulSyncAt
            .map { String(localized: "Abgerufen \(AppDateFormatter.relativeAge($0))") }
            ?? String(localized: "Noch nie abgerufen")
        let expiry = connection.consentExpiresAt
            .map { String(localized: "Freigabe bis \($0.formatted(date: .abbreviated, time: .omitted))") }
            ?? String(localized: "Freigabe ohne Ablaufdatum")

        return VStack(alignment: .leading, spacing: AppSpacing.s) {
            HStack(alignment: .center, spacing: AppSpacing.m) {
                IconTile(systemName: "building.columns.fill", color: AppPalette.information, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.displayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text("\(lastSync) · \(expiry)")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: AppSpacing.s)
                StatusBadge(
                    title: model.statusLabel(for: connection),
                    tone: needsReconnect ? .warning : .positive
                )
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(connection.displayName), \(model.statusLabel(for: connection)), \(lastSync), \(expiry)")

            if let issue, let issueMessage {
                Label(issueMessage, systemImage: issue == .blocked ? "xmark.octagon.fill" : "exclamationmark.circle.fill")
                    .font(AppTypography.metadata)
                    .foregroundStyle(issue == .blocked ? AppPalette.critical : AppPalette.warning)
                    .accessibilityLabel("Hinweis für \(connection.displayName): \(issueMessage)")
            }

            HStack(spacing: AppSpacing.s) {
                Spacer(minLength: 0)
                // Auch der automatische Abruf zeigt sich hier: Währenddessen
                // sind Trennen und Abrufen nicht anklickbar.
                if model.syncingConnectionID == connection.id
                    || dependencies.bankSyncCoordinator.isSyncing(connection) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Transaktionen von \(connection.displayName) werden abgerufen")
                } else {
                    if connection.provider == .enablebanking {
                        Button {
                            Task { await model.requestOlderTransactions(for: connection) }
                        } label: {
                            Label("Ältere Transaktionen …", systemImage: "clock.arrow.circlepath")
                        }
                        .controlSize(.small)
                        .help("Meldet dich erneut bei der Bank an und fragt einen längeren Zeitraum ab.")
                        .accessibilityLabel("Ältere Transaktionen von \(connection.displayName) anfragen")
                        .accessibilityIdentifier("consent-older-\(connection.id.uuidString)")
                    }
                    Button(role: .destructive) {
                        connectionPendingDisconnect = connection
                    } label: {
                        Label("Trennen …", systemImage: "link.badge.minus")
                    }
                    .controlSize(.small)
                    .accessibilityLabel("\(connection.displayName) trennen")
                    Button {
                        Task { await model.refreshConnection(connection) }
                    } label: {
                        Label("Jetzt abrufen", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Transaktionen von \(connection.displayName) jetzt abrufen")
                    .accessibilityIdentifier("consent-renew-\(connection.id.uuidString)")
                    .applyReconnectStyle(needsReconnect)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Credentials

    private var credentialsForm: some View {
        enableBankingCredentialsForm
    }

    /// Geführte Einrichtung: Anwendung und Konten entstehen im Control Panel
    /// von Enable Banking, die App führt durch die Schritte, lädt den
    /// Schlüssel und prüft danach die Anwendung (`GET /application`).
    private var enableBankingCredentialsForm: some View {
        Form {
            Section {
                setupStep(
                    1,
                    "Anwendung anlegen",
                    "Melde dich bei Enable Banking an und lege eine neue Anwendung an. Wähle als Umgebung Production. Eine Sandbox-Anwendung liefert nur Testdaten.",
                    // Die Application ID steht im Namen der Schlüsseldatei:
                    // ist sie da, gibt es die Anwendung.
                    done: !model.applicationIDInput.trimmingCharacters(in: .whitespaces).isEmpty
                )
                copyRow("Als Redirect-URL eintragen", BankConnectModel.setupRedirectURL)
                copyRow("Optional zusätzlich eintragen (Rücksprung in die App)", EnableBankingProviderFactory.appRedirectURL)
                if let privacy = BankConnectModel.privacyPolicyURL, let terms = BankConnectModel.termsURL {
                    copyRow("Als Privacy-URL eintragen", privacy)
                    copyRow("Als Terms-URL eintragen", terms)
                } else {
                    Text("Für Privacy- und Terms-URL verlangt Enable Banking je einen Link: Verlinke die Seiten PRIVACY und TERMS aus dem Repository der App. Als Datenschutz-E-Mail trägst du deine eigene Adresse ein.")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Text("Nach „Register“ lädt dein Browser den privaten Schlüssel als .pem-Datei herunter. Ihr Dateiname ist die Application ID.")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                Link(destination: BankConnectModel.controlPanelURL) {
                    Label("Control Panel öffnen", systemImage: "arrow.up.right.square")
                }
            }
            .untitledSection()

            Section {
                setupStep(
                    2,
                    "Eigene Konten verknüpfen",
                    "Klicke bei der neuen Anwendung auf „Activate by linking accounts“ und gib bei deiner Bank alle Konten frei, die die App sehen soll. Ohne Vertrag mit Enable Banking sind nur diese verknüpften Konten abrufbar."
                )
            }
            .untitledSection()

            Section {
                setupStep(3, "Schlüssel laden", "Wähle die heruntergeladene .pem-Datei oder ziehe sie hierher.", done: model.privateKeyInputIsValid)
                HStack(spacing: AppSpacing.s) {
                    Button {
                        importsKeyFile = true
                    } label: {
                        Label("Schlüsseldatei auswählen …", systemImage: "key")
                    }
                    if let message = model.keyFileMessage {
                        Label(message, systemImage: model.keyFileLoaded ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .font(AppTypography.metadata)
                            .foregroundStyle(model.keyFileLoaded ? AppPalette.positive : AppPalette.warning)
                    }
                }
                TextField("Application ID", text: $model.applicationIDInput)
                    .textContentType(.username)
                DisclosureGroup("Schlüssel stattdessen einfügen") {
                    VStack(alignment: .leading, spacing: AppSpacing.s) {
                        if revealsPrivateKey {
                            TextEditor(text: $model.privateKeyInput)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 120)
                                .accessibilityLabel("Privater Schlüssel (PEM), sichtbar")
                        } else {
                            SecureField("Privater Schlüssel (PEM)", text: $model.privateKeyInput)
                                .font(.system(.caption, design: .monospaced))
                                .textContentType(.password)
                                .accessibilityLabel("Privater Schlüssel (PEM), verdeckt")
                        }
                        Button {
                            revealsPrivateKey.toggle()
                        } label: {
                            Label(
                                revealsPrivateKey ? String(localized: "Privaten Schlüssel verbergen") : String(localized: "Privaten Schlüssel anzeigen"),
                                systemImage: revealsPrivateKey ? "eye.slash" : "eye"
                            )
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, AppSpacing.xs)
                }
            }
            .untitledSection()

            Section {
                setupStep(
                    4,
                    "Speichern und prüfen",
                    "Danach wählst du deine Bank und gibst sie im Browser frei."
                )
                Button {
                    Task { await model.saveCredentialsAndContinue() }
                } label: {
                    Label("Speichern & prüfen", systemImage: "checkmark.shield")
                }
                .primaryActionStyle()
                .disabled(!model.canSaveEnableBankingCredentials)
                if let validation = model.credentialsValidationMessage {
                    Label(validation, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.warning)
                        .font(.callout)
                }
            }
            .untitledSection()

            Section {
                Button(role: .destructive) {
                    confirmsCredentialDeletion = true
                } label: {
                    Label(credentialDeletionTitle, systemImage: "key.slash")
                }
            }
            .untitledSection()
        }
        .financeFormStyle()
        // Die heruntergeladene .pem-Datei direkt hineinziehen.
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            Task { await model.importPrivateKeyFile(at: url) }
            return true
        }
        .fileImporter(
            isPresented: $importsKeyFile,
            allowedContentTypes: Self.keyFileTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { await model.importPrivateKeyFile(at: url) }
            case .failure:
                model.keyFileSelectionFailed()
            }
        }
    }

    private static let keyFileTypes: [UTType] = {
        var types: [UTType] = [.plainText, .data]
        if let pem = UTType(filenameExtension: "pem") { types.insert(pem, at: 0) }
        return types
    }()

    /// `done`: der Schritt ist nachweislich erledigt (Häkchen statt Nummer).
    private func setupStep(_ number: Int, _ title: LocalizedStringResource, _ detail: LocalizedStringResource, done: Bool = false) -> some View {
        HStack(alignment: .top, spacing: AppSpacing.m) {
            Group {
                if done {
                    Image(systemName: "checkmark")
                        .font(AppTypography.metadata.weight(.bold))
                } else {
                    Text("\(number)")
                        .font(.callout.weight(.bold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Circle().fill(done ? AppPalette.positive : AppPalette.brand))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(done
            ? "Schritt \(number), erledigt: \(String(localized: title))."
            : "Schritt \(number): \(String(localized: title)). \(String(localized: detail))")
    }

    /// Wert zum Eintragen im Control Panel, mit Kopieren-Knopf.
    private func copyRow(_ label: LocalizedStringResource, _ value: String) -> some View {
        HStack(spacing: AppSpacing.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: AppSpacing.s)
            Button {
                copyToPasteboard(value)
                copiedValue = value
            } label: {
                Label(copiedValue == value ? String(localized: "Kopiert") : String(localized: "Kopieren"), systemImage: copiedValue == value ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.small)
            #if os(iOS)
            // Nur das Symbol: Der Platz gehört dem Wert, der sonst bis zur
            // Unkenntlichkeit gekürzt wird.
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            #endif
            .accessibilityLabel(String(localized: "\(String(localized: label)) kopieren"))
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    /// Vorabprüfung der Anwendung (Production-Banklauf): Was `GET /application`
    /// über Umgebung, Aktivierung und Redirect-URL sagt, bevor eine Bank
    /// angefasst wird.
    @ViewBuilder
    private var applicationStatus: some View {
        if model.isCheckingApplication {
            HStack(spacing: AppSpacing.s) {
                ProgressView().controlSize(.small)
                Text("Anwendung wird geprüft …")
            }
            .accessibilityLabel("Anwendung wird geprüft")
        } else if let info = model.applicationInfo {
            let ready = info.isActive && model.applicationWarnings.isEmpty
            HStack(spacing: AppSpacing.s) {
                Image(systemName: ready ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ready ? AppPalette.positive : AppPalette.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name).fontWeight(.medium)
                    Text("\(BankConnectModel.environmentLabel(info.environment)) · \(info.isActive ? String(localized: "aktiv") : String(localized: "inaktiv")) · \(info.countries.isEmpty ? String(localized: "Länder unbekannt") : info.countries.joined(separator: ", "))")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Erneut prüfen") { Task { await model.checkApplication() } }
                    .controlSize(.small)
                    .accessibilityLabel("Anwendung erneut prüfen")
            }
            .accessibilityElement(children: .combine)
            ForEach(model.applicationWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(AppTypography.metadata)
                    .foregroundStyle(AppPalette.warning)
            }
            if ready {
            }
        } else if let message = model.applicationCheckMessage {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(AppTypography.metadata)
                .foregroundStyle(AppPalette.warning)
            Button("Erneut prüfen") { Task { await model.checkApplication() } }
                .controlSize(.small)
                .accessibilityLabel("Anwendung erneut prüfen")
        } else {
            Button("Anwendung prüfen") { Task { await model.checkApplication() } }
                .controlSize(.small)
                .accessibilityLabel("Anwendung über die API prüfen")
        }
    }

    // MARK: - Institutions

    private var institutionsList: some View {
        Form {
            consentHealthSection

            // Probleme mit der Anwendung gehören nach oben, sonst scheitert
            // der Bank-Login erst im Browser.
            if applicationNeedsAttention {
                Section {
                    applicationStatus
                } header: {
                    Text("Anwendung prüfen")
                }
            }

            // Vor der Liste: Ohne Verknüpfung im Control Panel läuft die
            // Bankanmeldung durch, liefert aber keine Konten.
            Section {
                Label {
                    VStack(alignment: .leading, spacing: AppSpacing.xs) {
                        Text("Neue Bank? Zuerst bei Enable Banking verknüpfen")
                            .fontWeight(.medium)
                        Text("1. Im Control Panel bei deiner bestehenden Anwendung unten Land und Bank wählen und „Link“ klicken. Keine neue Anwendung anlegen.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                        Text("2. Danach die Bank hier auswählen. Ohne Schritt 1 klappt die Anmeldung, es kommen aber keine Konten an.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                        Link(destination: BankConnectModel.controlPanelURL) {
                            Label("Control Panel öffnen", systemImage: "arrow.up.right.square")
                                .font(AppTypography.metadata)
                        }
                    }
                } icon: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(AppPalette.information)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("bank-connect-link-first-hint")
            }
            .untitledSection()

            Section {
                bankSearchField
                institutionRows
            } header: {
                model.isSearching ? Text("Suchergebnisse") : Text("Bank hinzufügen")
            } footer: {
                institutionFooter
            }

            Section {
                DisclosureGroup("Erweitert") {
                    VStack(alignment: .leading, spacing: AppSpacing.m) {
                        if !applicationNeedsAttention {
                            applicationStatus
                        }
                        Divider()
                        Button(role: .destructive) {
                            confirmsCredentialDeletion = true
                        } label: {
                            Label(credentialDeletionTitle, systemImage: "key.slash")
                        }
                    }
                    .padding(.top, AppSpacing.xs)
                }
            }
            .untitledSection()
        }
        .financeFormStyle()
    }

    private var applicationNeedsAttention: Bool {
        model.applicationCheckMessage != nil || !model.applicationWarnings.isEmpty
            || (model.applicationInfo.map { !$0.isActive } ?? false)
    }

    private var credentialDeletionTitle: String {
        String(localized: "Enable-Banking-Schlüssel entfernen …")
    }

    /// Suchfeld mit Länderwahl, sichtbar im Dialog, nicht in der Toolbar.
    private var bankSearchField: some View {
        HStack(spacing: AppSpacing.s) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Bank suchen", text: $model.searchText, prompt: Text("Bank suchen, z. B. DKB"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .focused($searchFocused)
                    .accessibilityLabel("Bank suchen")
                    .accessibilityIdentifier("bank-search")
                if model.isSearching {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suche leeren")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .fill(AppPalette.sunken)
            )

            Menu {
                ForEach(model.availableCountries, id: \.self) { code in
                    Button {
                        Task { await model.selectCountry(code) }
                    } label: {
                        if code == model.country {
                            Label(BankConnectModel.countryName(code), systemImage: "checkmark")
                        } else {
                            Text(BankConnectModel.countryName(code))
                        }
                    }
                }
            } label: {
                Text(BankConnectModel.countryName(model.country))
            }
            .menuStyle(.button)
            .fixedSize()
            .accessibilityLabel("Land: \(BankConnectModel.countryName(model.country))")
            .accessibilityIdentifier("bank-country")
        }
        .onAppear { searchFocused = true }
    }

    @ViewBuilder
    private var institutionRows: some View {
        if model.isLoadingInstitutions {
            HStack(spacing: AppSpacing.s) {
                ProgressView().controlSize(.small)
                Text("Banken in \(BankConnectModel.countryName(model.country)) werden geladen …")
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, AppSpacing.xs)
        } else if model.isSearching {
            let result = model.searchResult
            if result.matches.isEmpty {
                Text("Keine Bank zu „\(model.searchText)“ in \(BankConnectModel.countryName(model.country)). Anders schreiben oder ein anderes Land wählen.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(result.matches) { institutionRow($0) }
            }
        } else {
            let popular = model.popularInstitutions
            let groups = model.groupShortcuts
            if !groups.isEmpty {
                HStack(spacing: AppSpacing.s) {
                    Text(groupShortcutQuestion(groups))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    ForEach(groups, id: \.self) { group in
                        Button(group) {
                            model.searchText = group + " "
                            searchFocused = true
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Nach \(group) suchen")
                    }
                }
            }
            if popular.isEmpty {
                Text("Gib oben den Namen deiner Bank ein.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(popular) { institutionRow($0) }
            }
        }
    }

    @ViewBuilder
    private var institutionFooter: some View {
        if model.isLoadingInstitutions {
            EmptyView()
        } else if model.isSearching {
            let hidden = model.searchResult.hiddenCount
            if hidden > 0 {
                Text("\(hidden) weitere Treffer. Genauer suchen, z. B. mit dem Ort.")
            } else {
                Text(connectFooter)
            }
        } else if !model.institutions.isEmpty {
            Text("Beliebte Banken. Alle \(model.institutions.count.formatted()) Banken in \(BankConnectModel.countryName(model.country)) findest du über die Suche.")
        }
    }

    private var connectFooter: String {
        String(localized: "Nach der Auswahl meldest du dich bei deiner Bank an und gibst den Lesezugriff frei.")
    }

    /// „Sparkasse, Volksbank oder PSD Bank?“: Gruppen als Frage, „oder“ vor
    /// dem letzten Eintrag.
    private func groupShortcutQuestion(_ groups: [String]) -> String {
        guard let last = groups.last, groups.count > 1 else {
            return "\(groups.first ?? "")?"
        }
        return String(localized: "\(groups.dropLast().joined(separator: ", ")) oder \(last)?")
    }

    private func institutionRow(_ institution: BankInstitution) -> some View {
        let connected = model.isConnected(institution)
        return Button {
            Task { await model.startConnection(for: institution) }
        } label: {
            HStack(spacing: AppSpacing.m) {
                BankLogo(name: institution.name, url: institution.logoURL)
                VStack(alignment: .leading, spacing: 2) {
                    Text(institution.name)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if connected {
                        Text("Bereits verbunden. Erneut auswählen gibt neu frei")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(AppTypography.metadata.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(connected ? String(localized: "\(institution.name), bereits verbunden") : String(localized: "\(institution.name) verbinden"))
    }

    // MARK: - Code Exchange (Enable Banking)

    private var stepOneHint: LocalizedStringResource {
        switch model.renewalPurpose {
        case .olderTransactions:
            "Ältere Transaktionen gibt es meist nur direkt nach einer frischen Anmeldung."
        case .reauthorize:
            "Zum Verlängern reicht „Standard der Bank“. Ein längerer Zeitraum holt zusätzlich ältere Transaktionen nach."
        case nil:
            "Mehr als etwa 90 Tage liefern nicht alle Banken."
        }
    }

    private func codeExchange(authorizationID: String, institutionName: String, authURL: URL?) -> some View {
        Form {
            Section {
                setupStep(
                    1,
                    "Zeitraum wählen",
                    stepOneHint
                )
                Picker("Transaktionen laden ab", selection: $model.historyRange) {
                    ForEach(BankConnectModel.HistoryRange.allCases) { range in
                        Text(range.title).tag(range)
                    }
                }
                .accessibilityIdentifier("bank-history-range")
            }
            .untitledSection()

            Section {
                setupStep(2, "Bei \(institutionName) anmelden", "Im Browser öffnet sich deine Bank. Melde dich an und gib die Konten frei.")
                if let authURL {
                    Button {
                        openURL(authURL)
                    } label: {
                        Label("Bank-Login öffnen", systemImage: "arrow.up.right.square")
                    }
                    .primaryActionStyle()
                }
            }
            .untitledSection()

            Section {
                if model.usesAppRedirect {
                    Label("Nach der Freigabe kehrt die Anmeldung von selbst hierher zurück. Falls nicht, die Adresse unten einfügen.", systemImage: "arrow.uturn.backward.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                setupStep(
                    3,
                    "Adresse einfügen",
                    "Danach landest du auf einer Seite von Enable Banking, die evtl. einen Fehler zeigt. Das ist normal. Kopiere die komplette Adresse aus der Adresszeile hierher."
                )
                TextField("Adresse mit Code", text: Binding(
                    get: { model.redirectURLInput == "https://enablebanking.com/redirect" ? "" : model.redirectURLInput },
                    set: { model.redirectURLInput = $0 }
                ), prompt: Text(verbatim: "https://enablebanking.com/redirect?code=…"))
                .labelsHidden()
                .font(.system(.callout, design: .monospaced))
                .accessibilityLabel("Adresse mit Code einfügen")

                Button {
                    Task { await model.finishWithRedirectURL(model.redirectURLInput) }
                } label: {
                    Label("Verbinden", systemImage: "link")
                }
                .primaryActionStyle()
                .disabled(
                    model.redirectURLInput.trimmingCharacters(in: .whitespaces).isEmpty
                        || model.redirectURLInput == "https://enablebanking.com/redirect"
                )
            }
            .untitledSection()

            if model.renewalPurpose == nil {
                Section {
                    Button {
                        model.chooseAnotherBank()
                    } label: {
                        Label("Andere Bank wählen", systemImage: "chevron.backward")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Zurück zur Bankauswahl")
                }
                .untitledSection()
            }
        }
        .financeFormStyle()
    }

    // MARK: - Result

    private func successSummary(accountsCreated: Int) -> some View {
        VStack(spacing: AppSpacing.l) {
            Spacer(minLength: 0)
            Image(systemName: "checkmark.circle.fill")
                .font(AppTypography.stateSymbol)
                .foregroundStyle(AppPalette.positive)
                .accessibilityHidden(true)
            VStack(spacing: AppSpacing.s) {
                Text("Bank verbunden")
                    .font(.title2.weight(.semibold))
                (accountsCreated == 1 ? Text("1 Konto abgerufen.") : Text("\(accountsCreated) Konten abgerufen."))
                    .foregroundStyle(.secondary)
            }
            if let validUntil = model.consentValidUntil {
                Label("Lesezugriff gültig bis \(AppDateFormatter.day(validUntil))", systemImage: "checkmark.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let notice = model.historyNotice {
                Label(notice, systemImage: "calendar")
                    .font(.callout)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: 380)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                            .fill(AppPalette.sunken)
                    )
            }
            Button("Fertig", action: onDone)
                .primaryActionStyle()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            Spacer(minLength: 0)
        }
        .padding(AppSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas)
        .accessibilityElement(children: .contain)
    }

    /// Freigabe ohne Konten: erklärt, wo die Bank freigeschaltet wird, und
    /// führt mit zwei Knöpfen zurück in denselben Ablauf.
    private func noAccountsView(institutionName: String) -> some View {
        VStack(spacing: AppSpacing.l) {
            Spacer(minLength: 0)
            Image(systemName: "tray")
                .font(AppTypography.stateSymbol)
                .foregroundStyle(AppPalette.warning)
                .accessibilityHidden(true)
            VStack(spacing: AppSpacing.s) {
                Text("\(institutionName) hat keine Konten freigegeben")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("Die Anmeldung bei \(institutionName) hat geklappt. Deine Enable-Banking-Anwendung gibt ohne Vertrag aber nur Konten heraus, die du dort im Control Panel verknüpft hast. Es wurde nichts gespeichert.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            VStack(alignment: .leading, spacing: AppSpacing.s) {
                setupHint(1, "Control Panel öffnen und deine bestehende Anwendung wählen. Keine neue Anwendung anlegen.")
                setupHint(2, "Dort Konten verknüpfen, \(institutionName) wählen und dich anmelden.")
                setupHint(3, "Hier „Erneut verbinden“ wählen.")
            }
            .frame(maxWidth: 460, alignment: .leading)
            ActionRow(alignment: .center) {
                Button("Control Panel öffnen", systemImage: "arrow.up.right.square") {
                    openURL(BankConnectModel.controlPanelURL)
                }
                Button("Erneut verbinden") {
                    Task { await model.retryAfterLinkingAccounts() }
                }
                .primaryActionStyle()
            }
            Button("Andere Bank wählen") {
                model.chooseAnotherBank()
            }
            #if os(macOS)
            .buttonStyle(.link)
            #else
            .buttonStyle(.borderless)
            #endif
            Spacer(minLength: 0)
        }
        .padding(AppSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    /// Nummerierter Hinweis; `text` als `LocalizedStringResource`, damit er
    /// wie `setupStep`/`copyRow` in den Katalog extrahiert und übersetzt wird.
    private func setupHint(_ number: Int, _ text: LocalizedStringResource) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
            Text("\(number).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(text)
        }
        .font(.callout)
    }

    private func failedView(_ message: String) -> some View {
        ErrorStateView(message: message, fallbackTitle: String(localized: "Verbindung nicht hergestellt")) {
            Task { await model.retryAfterFailure() }
        }
    }

    private func openURL(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

extension View {
    /// Ternäre ButtonStyles typisieren nicht (zwei verschiedene
    /// ButtonStyle-Typen), daher zwei getrennte Modifier-Pfade.
    @ViewBuilder
    func applyReconnectStyle(_ prominent: Bool) -> some View {
        if prominent {
            primaryActionStyle()
        } else {
            secondaryActionStyle()
        }
    }
}

/// Logo der Bank, solange es lädt oder fehlt ein Kachel mit Initialen.
private struct BankLogo: View {
    let name: String
    let url: URL?
    var size: CGFloat = 30

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(AppPalette.sunken)
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit().padding(size * 0.12)
                    } else {
                        initials
                    }
                }
            } else {
                initials
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var initials: some View {
        Text(Self.initials(of: name))
            .font(.system(size: size * 0.36, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
    }

    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.prefix(2).compactMap(\.first).map(String.init)
        return letters.joined().uppercased()
    }
}
