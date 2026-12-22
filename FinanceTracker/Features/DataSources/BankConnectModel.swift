import Foundation

@MainActor
@Observable
final class BankConnectModel {
    /// Nur, was dieser Typ nutzt (Roadmap 7.4, `DependencyCapabilities`).
    typealias Dependencies = any HasAccountRepository & HasBankInstitutionCache & HasBankProviderFactory & HasBankSyncCoordinator & HasBaseCurrency & HasCategoryRepository & HasChangeTracker & HasConnectionRepository & HasEnableBankingCredentialStore & HasImportBatchRepository & HasMerchantRepository & HasPreferences & HasRuleRepository & HasTransactionAnnotationRepository & HasTransactionRepository

    enum Phase: Equatable {
        case credentials
        case institutions
        case connecting
        /// Enable Banking: Redirect-URL mit `?code=` zurück in die App
        /// einfügen (`POST /sessions`).
        case codeExchange(authorizationID: String, institutionName: String, authURL: URL?)
        case checking
        case success(accountsCreated: Int)
        /// Freigabe bei der Bank hat geklappt, Enable Banking hat aber keine
        /// Konten herausgegeben: Ohne Vertrag liefert eine Anwendung nur
        /// Konten, die im Control Panel verknüpft sind.
        case noAccounts(institutionName: String)
        /// `retry` sagt, wo es nach „Erneut versuchen“ weitergeht, statt es
        /// aus Nebenzuständen zu erraten.
        case failed(String, retry: RetryTarget = .institutions)
    }

    enum RetryTarget: Equatable {
        /// Zugangsdaten erneut eingeben.
        case credentials
        /// Bankliste erneut laden bzw. Bank erneut wählen.
        case institutions
    }

    private let dependencies: Dependencies
    private let enableBankingCredentialStore: any EnableBankingCredentialStoring
    private let providerFactory: any BankProviderResolving

    private(set) var phase: Phase = .credentials

    // Enable Banking
    var applicationIDInput: String = ""
    var privateKeyInput: String = ""
    /// Redirect-URL, die im Control Panel registriert ist (Dev-Flow: Nutzer
    /// fügt die finale Browser-URL hier ein).
    var redirectURLInput: String = "https://enablebanking.com/redirect"

    private(set) var country: String = "DE"
    var searchText: String = ""

    private(set) var institutions: [BankInstitution] = []
    /// Laden der Bankliste (AGENTS #37). Gehört immer zur jüngsten Anfrage
    /// (`institutionsRequestID`); verspätete Antworten, Fehler und `defer`s
    /// älterer Anfragen ändern weder Liste noch Spinner noch Phase.
    private(set) var institutionsLoadState: LoadState = .idle
    var isLoadingInstitutions: Bool { institutionsLoadState.isLoading }
    /// Identität der jüngsten Bankliste-Anfrage. Ein Ländervergleich reicht
    /// nicht: Bei DE → AT → DE trüge die alte DE-Antwort dasselbe Land.
    private var institutionsRequestID = 0

    private var selectedInstitution: BankInstitution?
    private var pendingConnectionID: String?
    /// Zufallswert der laufenden Anmeldung. Die Bank schickt ihn in der
    /// Rückkehr-Adresse zurück; eine Adresse mit anderem oder ohne Wert
    /// gehört nicht zu dieser Anmeldung und schließt sie nicht ab.
    private(set) var pendingAuthorizationState: String?
    /// Eingabefehler der Zugangsdaten: bleiben im Formular, kein Fehlerschritt.
    private(set) var credentialsValidationMessage: String?
    private var provider: any BankDataProvider
    /// Die Anwendung kennt den App-Rücksprung: Die Anmeldung kehrt von selbst
    /// in die App zurück (Fallback bleibt das Einfügen der Adresse).
    private(set) var usesAppRedirect = false
    /// Nur der eingebaute Enable-Banking-Weg darf auf den App-Rücksprung
    /// umgestellt werden (Tests geben eigene Provider vor).
    private let canSwitchToAppRedirect: Bool

    // MARK: - Consent-Health (P1, PSD2 read-only)

    /// Reine Consent-Auswertung (T-10d-Banner, SCA ≤180d), kein Netzwerk,
    /// kein Singleton.
    private let healthEvaluator = ConnectionHealthEvaluator()

    private(set) var connections: [Connection] = []
    /// Laden der Verbindungsliste (AGENTS #37); Trennen-Fehler stehen in
    /// `connectionsActionError`.
    private(set) var connectionsLoadState: LoadState = .idle
    private(set) var connectionsActionError: String?
    var isLoadingConnections: Bool { connectionsLoadState.isLoading }
    private(set) var syncingConnectionID: UUID?
    /// 3-Wege-Sync-Fehler pro Connection (silent-retry vs. Re-Auth vs. blockiert).
    private(set) var syncIssues: [UUID: SyncFailureKind] = [:]
    private(set) var syncIssueMessages: [UUID: String] = [:]
    private(set) var lastSyncNotice: String?

    // MARK: - Vorabprüfung der Anwendung (Production-Banklauf)

    /// Ergebnis von `GET /application`: Umgebung, Aktivierung, Redirect-URLs.
    private(set) var applicationInfo: BankApplicationInfo?
    private(set) var applicationCheckMessage: String?
    private(set) var isCheckingApplication = false

    init(
        dependencies: Dependencies,
        enableBankingCredentialStore: (any EnableBankingCredentialStoring)? = nil,
        providerFactory: (any BankProviderResolving)? = nil
    ) {
        self.dependencies = dependencies
        let enableBankingCredentialStore = enableBankingCredentialStore ?? dependencies.enableBankingCredentialStore
        self.enableBankingCredentialStore = enableBankingCredentialStore
        self.canSwitchToAppRedirect = providerFactory == nil
        self.providerFactory = providerFactory ?? EnableBankingProviderFactory(
            redirectURL: EnableBankingProviderFactory.defaultRedirectURL,
            credentialStore: enableBankingCredentialStore
        )
        self.provider = self.providerFactory.makeBankDataProvider()
    }

    // MARK: - Zeitraum der Umsätze

    /// Wie weit der erste Abruf nach dem Verbinden zurückgehen soll.
    enum HistoryRange: String, CaseIterable, Identifiable, Sendable {
        case bankDefault
        case oneYear
        case twoYears

        var id: String { rawValue }

        var title: String {
            switch self {
            case .bankDefault: String(localized: "Standard der Bank (meist 90 Tage)")
            case .oneYear: String(localized: "Ein Jahr")
            case .twoYears: String(localized: "Zwei Jahre")
            }
        }

        /// `nil` = kein Startdatum mitschicken, die Bank entscheidet.
        func startDate(now: Date, calendar: Calendar = .current) -> Date? {
            switch self {
            case .bankDefault: nil
            case .oneYear: calendar.date(byAdding: .year, value: -1, to: calendar.startOfDay(for: now))
            case .twoYears: calendar.date(byAdding: .year, value: -2, to: calendar.startOfDay(for: now))
            }
        }
    }

    var historyRange: HistoryRange = .bankDefault

    /// Was nach dem Verbinden tatsächlich geliefert wurde, ehrlich, auch
    /// wenn die Bank weniger herausgibt als angefragt.
    private(set) var historyNotice: String?

    /// Wofür eine bestehende Verbindung gerade neu freigegeben wird.
    enum RenewalPurpose: Sendable, Equatable {
        /// Freigabe verlängern (läuft bald ab oder ist abgelaufen).
        case reauthorize
        /// Längeren Zeitraum laden: braucht ebenfalls eine frische Freigabe.
        case olderTransactions
    }

    private(set) var renewalPurpose: RenewalPurpose?
    /// Letzter erfolgreicher Abruf der Verbindung, die gerade erneuert wird.
    private var renewedLastSync: Date?

    /// Bis wann die Bank den Lesezugriff nach dem Verbinden erlaubt.
    private(set) var consentValidUntil: Date?

    /// Ob gerade ältere Umsätze für eine bestehende Verbindung angefragt werden.
    var isRequestingOlderTransactions: Bool { renewalPurpose == .olderTransactions }

    nonisolated static func historyNotice(requestedStart: Date?, earliestDelivered: Date?) -> String? {
        guard let earliestDelivered else {
            return requestedStart == nil ? nil : String(localized: "Die Bank hat für diesen Zeitraum keine Transaktionen geliefert.")
        }
        let delivered = AppDateFormatter.day(earliestDelivered)
        guard let requestedStart else {
            return String(localized: "Transaktionen ab \(delivered) geladen.")
        }
        // Ein Monat Spielraum: Ein Konto ohne Umsätze in den ersten Wochen
        // des Zeitraums ist keine Kürzung durch die Bank.
        let tolerance: TimeInterval = 31 * 24 * 60 * 60
        if earliestDelivered.timeIntervalSince(requestedStart) > tolerance {
            return String(localized: "Angefragt ab \(AppDateFormatter.day(requestedStart)), die Bank hat Transaktionen ab \(delivered) geliefert. Ältere Monate kannst du per Datei-Import ergänzen.")
        }
        return String(localized: "Transaktionen ab \(delivered) geladen.")
    }

    /// Für eine bestehende Verbindung ältere Umsätze holen: Das geht nur mit
    /// einer frischen Freigabe bei der Bank; viele Banken geben mehr als 90
    /// Tage nur direkt nach der Anmeldung heraus. Konten und bereits
    /// vorhandene Buchungen werden dabei wiederverwendet, nicht dupliziert.
    func requestOlderTransactions(for connection: Connection) async {
        await renew(connection, purpose: .olderTransactions)
    }

    /// Freigabe einer bestehenden Verbindung erneuern, mit der vollen
    /// Laufzeit, die die Bank erlaubt. Der Zeitraum bleibt wählbar.
    func reauthorize(_ connection: Connection) async {
        await renew(connection, purpose: .reauthorize)
    }

    private func renew(_ connection: Connection, purpose: RenewalPurpose) async {
        guard let institutionID = connection.institutionID,
              let name = institutionID.split(separator: "|", maxSplits: 1).last.map(String.init),
              !name.isEmpty else { return }
        renewalPurpose = purpose
        renewedLastSync = connection.lastSuccessfulSyncAt
        if purpose == .olderTransactions, historyRange == .bankDefault { historyRange = .oneYear }
        let institution = institutions.first { $0.id == institutionID }
            ?? BankInstitution(id: institutionID, name: name, bic: nil, transactionTotalDays: nil)
        await startConnection(for: institution)
    }

    /// Nach einer neuen Freigabe für dieselbe Bank hängen die Konten an der
    /// neuen Verbindung; die alte ist leer und wird entfernt, damit die Bank
    /// nicht doppelt in der Liste steht.
    private func removeSupersededConnections(keeping connection: Connection) async {
        do {
            let accounts = try await dependencies.accountRepository.accounts()
            let usedConnectionIDs = Set(accounts.compactMap(\.connectionID))
            let superseded = try await dependencies.connectionRepository.connections().filter {
                $0.id != connection.id
                    && $0.provider == connection.provider
                    && $0.institutionID == connection.institutionID
                    && !usedConnectionIDs.contains($0.id)
            }
            for old in superseded {
                try await dependencies.connectionRepository.delete(id: old.id)
            }
        } catch {
            // Aufräumen ist Zusatz; die neue Verbindung steht bereits.
        }
    }

    // MARK: - Geführte Einrichtung (Enable Banking)

    static let controlPanelURL = URL(string: "https://enablebanking.com/cp/applications")!

    /// Datenschutz- und Nutzungsbedingungen der App (PRIVACY.md/TERMS.md im
    /// Repository), gleich für alle Installationen, deshalb kann jeder sie
    /// in seiner Enable-Banking-Anwendung eintragen.
    static let privacyPolicyURL: String? = "https://github.com/Klabautter/FinanceTracker/blob/main/PRIVACY.md"
    static let termsURL: String? = "https://github.com/Klabautter/FinanceTracker/blob/main/TERMS.md"

    /// Muss in der Enable-Banking-Anwendung als Redirect-URL stehen.
    static var setupRedirectURL: String { EnableBankingProviderFactory.defaultRedirectURL }

    /// Rückmeldung zur geladenen Schlüsseldatei (Erfolg oder Problem).
    private(set) var keyFileMessage: String?
    private(set) var keyFileLoaded = false

    /// Das Control Panel speichert den Schlüssel als „<Application ID>.pem".
    /// Liefert die ID, wenn der Dateiname so aussieht.
    nonisolated static func applicationID(fromKeyFileName fileName: String) -> String? {
        let stem = (fileName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Browser hängen bei doppeltem Download „ (1)" an.
        let base = stem.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
        return UUID(uuidString: base) != nil ? base.lowercased() : nil
    }

    /// Ob der eingegebene Schlüssel ein lesbarer privater Schlüssel ist.
    var privateKeyInputIsValid: Bool {
        let trimmed = privateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && (try? EnableBankingJWTSigner.loadPrivateKey(pem: trimmed)) != nil
    }

    var canSaveEnableBankingCredentials: Bool {
        !applicationIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && privateKeyInputIsValid
    }

    /// Lädt die vom Control Panel heruntergeladene .pem-Datei. Die
    /// Application ID wird aus dem Dateinamen übernommen, wenn das Feld noch
    /// leer ist.
    func importPrivateKeyFile(at url: URL) async {
        let content: String?
        do {
            content = try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                // Ein Schlüssel ist wenige KB groß; alles Größere ist keiner.
                guard data.count < 64 * 1_024 else { return nil }
                return String(data: data, encoding: .utf8)
            }.value
        } catch {
            content = nil
        }
        guard let pem = content?.trimmingCharacters(in: .whitespacesAndNewlines),
              (try? EnableBankingJWTSigner.loadPrivateKey(pem: pem)) != nil else {
            keyFileLoaded = false
            keyFileMessage = String(localized: "Diese Datei enthält keinen lesbaren privaten Schlüssel. Wähle die .pem-Datei, die beim Anlegen der Anwendung heruntergeladen wurde.")
            return
        }
        privateKeyInput = pem
        keyFileLoaded = true
        if applicationIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let applicationID = Self.applicationID(fromKeyFileName: url.lastPathComponent) {
            applicationIDInput = applicationID
            keyFileMessage = String(localized: "Schlüssel geladen, Application ID aus dem Dateinamen übernommen.")
        } else {
            keyFileMessage = String(localized: "Schlüssel geladen.")
        }
    }

    func keyFileSelectionFailed() {
        keyFileLoaded = false
        keyFileMessage = String(localized: "Die Datei konnte nicht geöffnet werden.")
    }

    /// Ob gerade geprüft wird, ob Zugangsdaten im Schlüsselbund liegen.
    private(set) var isLoadingStoredCredentials = false

    /// Liest den Schlüsselbund im Hintergrund: Wartet macOS dort auf die
    /// Freigabe durch den Nutzer, bleibt die App bedienbar.
    func loadStoredCredentialsIfNeeded() async {
        guard phase == .credentials, !isLoadingStoredCredentials else { return }
        isLoadingStoredCredentials = true
        defer { isLoadingStoredCredentials = false }
        let store = enableBankingCredentialStore
        let hasCredentials = await Task.detached {
            store.readApplicationID() != nil && store.readPrivateKey() != nil
        }.value
        guard hasCredentials, phase == .credentials else { return }
        phase = .institutions
        await loadInstitutions()
        await checkApplication()
    }

    /// Prüft Zugangsdaten und Setup der Anwendung ohne Bankkontakt. Fehler
    /// blockieren den Ablauf nicht, werden aber sichtbar gemacht.
    func checkApplication() async {
        guard let checker = provider as? BankApplicationInfoProviding else { return }
        guard !isCheckingApplication else { return }
        isCheckingApplication = true
        defer { isCheckingApplication = false }
        applicationCheckMessage = nil
        do {
            let info = try await checker.applicationInfo()
            applicationInfo = info
            adoptAppRedirectIfRegistered(info)
            BankSyncService.logger.info("Anwendung geprüft: \(String(describing: info.environment), privacy: .public), aktiv=\(info.isActive, privacy: .public), \(info.redirectURLs.count, privacy: .public) Redirect-URLs")
        } catch {
            applicationInfo = nil
            applicationCheckMessage = Self.applicationCheckFailureMessage(error)
            BankSyncService.logger.error("Anwendungsprüfung fehlgeschlagen: \(BankSyncService.describe(error), privacy: .public)")
        }
    }

    static func applicationCheckFailureMessage(_ error: Error) -> String {
        if case BankProviderError.requestFailed(_, let status, _) = error {
            if status == 401 || status == 403 {
                return String(localized: "Enable Banking lehnt die Zugangsdaten ab (HTTP \(status)). Application ID und privater Schlüssel passen nicht zusammen, oder die Anwendung ist gesperrt.")
            }
            return String(localized: "Enable Banking hat die Prüfung der Anwendung nicht beantwortet (HTTP \(status)). Bitte in ein paar Minuten erneut versuchen; die Zugangsdaten bleiben gespeichert.")
        }
        return String(localized: "Die Anwendung konnte nicht geprüft werden. Prüfe die Internetverbindung.")
    }

    /// Hinweise vor dem echten Banklauf: reine Darstellung, testbar.
    static func applicationWarnings(_ info: BankApplicationInfo, redirectURL: String) -> [String] {
        var warnings: [String] = []
        switch info.environment {
        case .sandbox:
            warnings.append(String(localized: "Sandbox-Anwendung: Es kommen nur Testdaten (Mock ASPSP), keine echten Konten."))
        case .unknown(let raw):
            warnings.append(String(localized: "Unbekannte Umgebung „\(raw)“. Bitte im Control Panel prüfen."))
        case .production:
            break
        }
        if !info.isActive {
            warnings.append(String(localized: "Die Anwendung ist inaktiv. Im Control Panel „Activate by linking accounts“ für die eigenen Konten ausführen."))
        }
        // Verglichen wird nur die Adresse ohne `?state=…&code=…`: Nach einer
        // Freigabe steht im Feld die vollständige Rücksprung-URL der Bank.
        if let base = redirectBase(redirectURL),
           !info.redirectURLs.contains(where: { redirectBase($0) == base }) {
            warnings.append(String(localized: "Die Redirect-URL \(base) ist in der Anwendung nicht hinterlegt, die Bank-Autorisierung würde scheitern."))
        }
        return warnings
    }

    /// Redirect-URL ohne Query, Fragment und abschließenden Schrägstrich;
    /// `nil` für leere Eingaben.
    static func redirectBase(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard var components = URLComponents(string: trimmed) else { return trimmed }
        components.query = nil
        components.fragment = nil
        var base = components.string ?? trimmed
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    var applicationWarnings: [String] {
        applicationInfo.map { Self.applicationWarnings($0, redirectURL: redirectURLInput) } ?? []
    }

    static func environmentLabel(_ environment: BankApplicationInfo.Environment) -> String {
        switch environment {
        case .production: "Production"
        case .sandbox: "Sandbox"
        case .unknown(let raw): raw.isEmpty ? String(localized: "Unbekannt") : raw
        }
    }

    func saveCredentialsAndContinue() async {
        let trimmedAppID = applicationIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = privateKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAppID.isEmpty, !trimmedKey.isEmpty else {
            credentialsValidationMessage = String(localized: "Bitte Application ID und privaten Schlüssel einfügen.")
            return
        }
        credentialsValidationMessage = nil
        // Schlüssel validieren BEVOR er gespeichert wird: ein kaputter
        // PEM soll nicht erst beim Auth-Aufruf auffallen.
        do {
            _ = try EnableBankingJWTSigner.loadPrivateKey(pem: trimmedKey)
        } catch {
            credentialsValidationMessage = String(localized: "Der private Schlüssel konnte nicht gelesen werden. Bitte die komplette .pem-Datei (inkl. BEGIN/END-Zeilen) einfügen.")
            return
        }
        do {
            try enableBankingCredentialStore.save(applicationID: trimmedAppID, privateKeyPEM: trimmedKey)
            applicationIDInput = ""
            privateKeyInput = ""
            phase = .institutions
            await loadInstitutions()
            await checkApplication()
        } catch {
            phase = .failed(String(localized: "Die Zugangsdaten konnten nicht gespeichert werden."), retry: .credentials)
        }
    }

    /// Banken, die vom Löschen des Anbieter-Schlüssels betroffen wären; der
    /// Schlüssel gilt für alle Verbindungen dieses Anbieters.
    var banksUsingCredentials: [String] {
        connections.filter { $0.provider == .enablebanking }.map(\.displayName)
    }

    func deleteCredentials() {
        applicationInfo = nil
        applicationCheckMessage = nil
        enableBankingCredentialStore.deleteAll()
        applicationIDInput = ""
        privateKeyInput = ""
        credentialsValidationMessage = nil
        selectedInstitution = nil
        pendingConnectionID = nil
        pendingAuthorizationState = nil
        renewalPurpose = nil
        // Eine noch laufende Bankliste-Anfrage darf den Zugangsdaten-Schritt
        // weder mit einem Fehler überdecken noch eine Liste nachreichen.
        invalidateInstitutionsRequest()
        phase = .credentials
    }

    func loadInstitutions() async {
        institutionsRequestID &+= 1
        let requestID = institutionsRequestID
        let requestedCountry = country
        let requestProvider = provider
        let cache = dependencies.bankInstitutionCache
        let providerKey = ConnectionProvider.enablebanking.rawValue
        // Schon während der Cache-Abfrage darf keine Bank aus dem vorigen
        // Land unter der neuen Länderüberschrift auswählbar sein.
        institutions = []
        institutionsLoadState = .loading
        // Endet diese Anfrage ohne Ergebnis (Abbruch), bleibt kein Spinner
        // stehen; den Spinner einer neueren Anfrage fasst sie nicht an.
        defer {
            if requestID == institutionsRequestID, institutionsLoadState.isLoading {
                institutionsLoadState = .idle
            }
        }

        let cached = await cache.institutions(provider: providerKey, country: requestedCountry)
        guard requestID == institutionsRequestID, !Task.isCancelled else { return }
        if let cached {
            institutions = cached
            institutionsLoadState = .loaded
            return
        }
        do {
            let loaded = try await requestProvider.institutions(country: requestedCountry)
            // Auch den Cache schützen. Sonst könnte eine verspätete erste
            // DE-Antwort beim nächsten Öffnen die aktuelle DE-Liste ersetzen.
            guard requestID == institutionsRequestID, !Task.isCancelled else { return }
            await cache.store(loaded, provider: providerKey, country: requestedCountry)
            // Inzwischen neu angefragt (anderes Land, Zurück, Zugangsdaten
            // gelöscht): Dann gilt die neuere Anfrage.
            guard requestID == institutionsRequestID, !Task.isCancelled else { return }
            institutions = loaded
            institutionsLoadState = .loaded
        } catch {
            guard requestID == institutionsRequestID else { return }
            // Abbruch ist kein Ladefehler: `defer` setzt auf `.idle`, das
            // nächste Öffnen lädt neu.
            if error is CancellationError || Task.isCancelled { return }
            let message = String(localized: "Die Banken konnten nicht geladen werden. Prüfe die Internetverbindung.")
            institutionsLoadState = .failed(message)
            // Nur die Bankauswahl wird zum Fehlerschritt; eine inzwischen
            // laufende Anmeldung bleibt unberührt.
            if phase == .institutions {
                phase = .failed(message)
            }
        }
    }

    /// Verwirft die laufende Bankliste-Anfrage: Ihre Antwort kommt nicht mehr an.
    private func invalidateInstitutionsRequest() {
        institutionsRequestID &+= 1
        institutions = []
        institutionsLoadState = .idle
    }

    /// Zurück zur Bankauswahl. Ist die Liste leer, weil ihr Laden
    /// fehlschlug, erscheint derselbe Fehlerschritt wie beim Laden selbst
    /// (mit „Erneut versuchen“) statt einer leeren Auswahl.
    private func showInstitutions() {
        if institutions.isEmpty, let message = institutionsLoadState.failureMessage {
            phase = .failed(message)
        } else {
            phase = .institutions
        }
    }

    // MARK: - Bankauswahl

    /// Ohne Suche: die bekanntesten Banken des Landes statt tausender Zeilen.
    var popularInstitutions: [BankInstitution] {
        BankInstitutionSearch.popular(in: institutions, country: country)
    }

    /// „Sparkasse", „Volksbank" …: starten die Suche statt eine Filiale zu raten.
    var groupShortcuts: [String] {
        BankInstitutionSearch.groupShortcuts(in: institutions, country: country)
    }

    var searchResult: BankInstitutionSearch.Result {
        BankInstitutionSearch.search(searchText, in: institutions)
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Länder der eigenen Anwendung (laut Enable Banking), sonst eine
    /// Auswahl der Länder, die der Anbieter abdeckt.
    var availableCountries: [String] {
        let fromApplication = applicationInfo?.countries.map { $0.uppercased() } ?? []
        var codes = fromApplication.isEmpty ? Self.defaultCountries : fromApplication
        if !codes.contains(country) { codes.append(country) }
        return codes.sorted { Self.countryName($0).localizedCompare(Self.countryName($1)) == .orderedAscending }
    }

    static let defaultCountries = [
        "AT", "BE", "CH", "CZ", "DE", "DK", "EE", "ES", "FI", "FR", "GB", "IE",
        "IT", "LT", "LU", "LV", "NL", "NO", "PL", "PT", "SE"
    ]

    static func countryName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    /// Wählt ein anderes Land und lädt dessen Banken.
    func selectCountry(_ code: String) async {
        guard code != country else { return }
        country = code
        searchText = ""
        await loadInstitutions()
    }

    /// Ob für diese Bank schon eine Verbindung besteht.
    func isConnected(_ institution: BankInstitution) -> Bool {
        connections.contains { $0.institutionID == institution.id }
    }

    // MARK: - Eine Verbindung trennen

    /// Trennt nur diese Bank. Ihre Konten und Buchungen bleiben erhalten,
    /// die Zugangsdaten des Anbieters und andere Banken bleiben unberührt.
    func disconnect(_ connection: Connection) async {
        do {
            try await DisconnectBankConnection(
                connectionRepository: dependencies.connectionRepository
            )(connection)
            syncIssues[connection.id] = nil
            syncIssueMessages[connection.id] = nil
            lastSyncNotice = String(localized: "\(connection.displayName) getrennt. Die Konten findest du unter „Getrennte Konten“.")
            dependencies.changeTracker.markChanged()
            await loadConnections()
        } catch {
            connectionsActionError = String(localized: "\(connection.displayName) konnte nicht getrennt werden.")
            // Gespeicherten Stand neu laden, damit die Liste nicht von einem
            // angenommenen Zustand abweicht.
            await loadConnections()
        }
    }

    func startConnection(for institution: BankInstitution) async {
        selectedInstitution = institution
        phase = .connecting

        do {
            let state = UUID().uuidString
            let result = try await provider.createConnection(institutionID: institution.id, redirectURL: nil, state: state)
            pendingConnectionID = result.connectionID
            pendingAuthorizationState = state
            phase = .codeExchange(
                authorizationID: result.connectionID,
                institutionName: institution.name,
                authURL: result.authorizationURL
            )
        } catch {
            phase = .failed(String(localized: "Die Verbindung zur Bank konnte nicht initialisiert werden."))
        }
    }

    // MARK: - Enable Banking: App-Rücksprung

    /// Ist der App-Rücksprung in der Anwendung eingetragen, läuft die
    /// Anmeldung darüber; sonst bleibt alles beim Einfügen der Adresse.
    func adoptAppRedirectIfRegistered(_ info: BankApplicationInfo) {
        guard canSwitchToAppRedirect,
              info.redirectURLs.contains(EnableBankingProviderFactory.appRedirectURL),
              !usesAppRedirect else { return }
        provider = EnableBankingProviderFactory(
            redirectURL: EnableBankingProviderFactory.appRedirectURL,
            credentialStore: enableBankingCredentialStore
        ).makeBankDataProvider()
        usesAppRedirect = true
    }

    /// Eine von der Bank zurückgeschickte App-Adresse (`financetracker://…`)
    /// schließt die Anmeldung ab, als wäre sie eingefügt worden.
    func handleIncomingURL(_ url: URL) async {
        guard url.scheme == "financetracker", url.host() == "bank-callback",
              case .codeExchange = phase else { return }
        // Jede App und jede Webseite kann diese Adresse öffnen. Eine Rückkehr
        // ohne den Wert der laufenden Anmeldung wird ignoriert, die
        // Anmeldung bleibt offen.
        guard Self.returnedState(in: url) == pendingAuthorizationState else {
            BankSyncService.logger.error("Autorisierung: Rückkehr mit fremdem state ignoriert")
            return
        }
        await finishWithRedirectURL(url.absoluteString)
    }

    // MARK: - Enable Banking: Code-Exchange

    /// Extrahiert den `code` aus der eingefügten Redirect-URL (nimmt die
    /// letzte URL im Text) und finalisiert die Verbindung.
    func finishWithRedirectURL(_ text: String) async {
        guard pendingConnectionID != nil,
              let institution = selectedInstitution else { return }

        guard let url = Self.firstURL(in: text),
              let code = url.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty else {
            phase = .failed(String(localized: "In der eingefügten URL fehlt der Parameter „code“. Bitte die komplette URL nach der Bank-Autorisierung einfügen."))
            return
        }
        if let expected = pendingAuthorizationState, Self.returnedState(in: url.url) != expected {
            phase = .failed(String(localized: "Die eingefügte URL gehört nicht zu dieser Anmeldung. Bitte die Bank-Autorisierung neu starten und die URL einfügen, die danach erscheint."))
            return
        }

        phase = .checking
        BankSyncService.logger.info("Autorisierung: Code-Tausch für \(institution.name, privacy: .public) gestartet")
        do {
            let sessionID = try await provider.authorizeSession(code: code)
            pendingConnectionID = sessionID
            // Einmalwert: nach dem Tausch gilt er für keine weitere Rückkehr.
            pendingAuthorizationState = nil
            BankSyncService.logger.info("Autorisierung: Session …\(sessionID.suffix(4), privacy: .private(mask: .hash)) angelegt")

            let service = BankSyncService(dependencies: dependencies, provider: provider)
            let connection = try await service.connect(
                institution: institution,
                providerConnectionID: sessionID,
                linkedAccountIDs: [],
                providerRaw: .enablebanking
            )
            let requestedStart = historyRange.startDate(now: Date())
            // Nach einer Erneuerung ab dem letzten Abruf weiter (sieben Tage
            // Überlappung, Dubletten fängt der Abgleich), statt den ganzen
            // Zeitraum der Bank erneut zu laden.
            let resumeStart = requestedStart == nil && renewalPurpose == .reauthorize
                ? Self.resumeStart(afterLastSync: renewedLastSync)
                : nil
            // Über den Koordinator: Der automatische Abruf darf die neue
            // Verbindung nicht gleichzeitig abrufen.
            let result = try await dependencies.bankSyncCoordinator.sync(
                connection,
                historyStart: requestedStart ?? resumeStart,
                provider: provider,
                dependencies: dependencies
            )
            if result.accountsSynced == 0 {
                // Keine leere Verbindung als „Verbunden“ stehen lassen; eine
                // bestehende Verbindung derselben Bank bleibt unberührt.
                BankSyncService.logger.info("Autorisierung: \(institution.name, privacy: .public) lieferte keine Konten, Verbindung verworfen")
                try? await dependencies.connectionRepository.delete(id: connection.id)
                pendingConnectionID = nil
                pendingAuthorizationState = nil
                renewalPurpose = nil
                phase = .noAccounts(institutionName: institution.name)
                dependencies.changeTracker.markChanged()
                await loadConnections()
                return
            }
            historyNotice = Self.historyNotice(requestedStart: requestedStart, earliestDelivered: result.earliestBookingDate)
            await removeSupersededConnections(keeping: connection)
            consentValidUntil = try? await dependencies.connectionRepository.connections()
                .first { $0.id == connection.id }?.consentExpiresAt
            renewalPurpose = nil
            phase = .success(accountsCreated: result.accountsSynced)
            dependencies.changeTracker.markChanged()
            await loadConnections()
        } catch {
            // Rule 17/§38: Die konkrete Ursache sichtbar machen. Enable
            // Banking meldet im Fehler-Body z. B. abgelaufene Codes.
            BankSyncService.logger.error("Autorisierung fehlgeschlagen: \(BankSyncService.describe(error), privacy: .public)")
            phase = .failed(Self.authorizationFailureMessage(error))
        }
    }

    /// Abrufbeginn nach einer Erneuerung: letzter Abruf minus Überlappung.
    nonisolated static func resumeStart(afterLastSync lastSync: Date?, calendar: Calendar = .current) -> Date? {
        lastSync.flatMap { calendar.date(byAdding: .day, value: -7, to: $0) }
    }

    static func authorizationFailureMessage(_ error: Error) -> String {
        BankErrorPresentation.message(for: error) + "\n"
            + String(localized: "Ein Anmeldecode gilt nur einmal: Bank-Anmeldung bitte neu starten.")
    }

    /// Der `state`, den die Bank in der Rückkehr-Adresse zurückschickt.
    static func returnedState(in url: URL?) -> String? {
        guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return components.queryItems?.first(where: { $0.name == "state" })?.value
    }

    static func firstURL(in text: String) -> URLComponents? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        let matches = detector?.matches(in: text, range: range) ?? []
        for match in matches.reversed() {
            if let url = match.url { return URLComponents(url: url, resolvingAgainstBaseURL: false) }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URLComponents(string: trimmed)
    }

    /// Zurück zur Bankauswahl, ohne die Freigabe abzuschließen. Die bei
    /// Enable Banking angelegte Anfrage verfällt von selbst.
    func chooseAnotherBank() {
        selectedInstitution = nil
        pendingConnectionID = nil
        pendingAuthorizationState = nil
        // Eine abgebrochene Erneuerung ist keine mehr: die nächste Wahl
        // ist eine normale Verbindung.
        renewalPurpose = nil
        redirectURLInput = "https://enablebanking.com/redirect"
        showInstitutions()
    }

    /// Nach dem Verknüpfen im Control Panel dieselbe Bank erneut freigeben.
    func retryAfterLinkingAccounts() async {
        guard let institution = selectedInstitution else {
            showInstitutions()
            return
        }
        await startConnection(for: institution)
    }

    func retryAfterFailure() async {
        guard case .failed(_, let retry) = phase else { return }
        renewalPurpose = nil
        switch retry {
        case .credentials:
            phase = .credentials
        case .institutions:
            phase = .institutions
            if institutions.isEmpty { await loadInstitutions() }
        }
    }

    // MARK: - Consent-Health: Laden, Einstufen, Erneuern

    /// Lädt bestehende Connections (read-only) für Banner + Pro-Connection-Zeile.
    func loadConnections() async {
        guard !isLoadingConnections else { return }
        connectionsLoadState = .loading
        var failure: String?
        defer { connectionsLoadState = failure.map { .failed($0) } ?? .loaded }
        do {
            let fetched = try await dependencies.connectionRepository.connections()
            connections = fetched.sorted { $0.updatedAt > $1.updatedAt }
        } catch {
            failure = String(localized: "Die Bankverbindungen konnten nicht geladen werden.")
        }
    }

    func health(for connection: Connection, now: Date = Date()) -> ConnectionHealth {
        healthEvaluator.health(for: connection, now: now)
    }

    /// Banner-Quelle (T-10d + abgelaufen, ohne blockierte).
    var attentionConnections: [Connection] {
        healthEvaluator.connectionsNeedingAttention(in: connections)
    }

    var showsConsentBanner: Bool { !attentionConnections.isEmpty }

    var consentBannerMessage: String? {
        healthEvaluator.bannerMessage(for: attentionConnections)
    }

    func syncIssue(for connection: Connection) -> SyncFailureKind? {
        syncIssues[connection.id]
    }

    func syncIssueMessage(for connection: Connection) -> String? {
        syncIssueMessages[connection.id]
    }

    func statusLabel(for connection: Connection, now: Date = Date()) -> String {
        ConnectionStatusPresentation.label(for: connection, health: health(for: connection, now: now), now: now)
    }

    func needsReconnect(_ connection: Connection, now: Date = Date()) -> Bool {
        ConnectionStatusPresentation.needsReconnect(connection, health: health(for: connection, now: now), now: now)
    }

    /// Erneuter Sync einer bestehenden Connection (read-only: kein neuer
    /// Zahlungs-Flow). Fehler werden 3-wege-klassifiziert statt still
    /// verworfen.
    func refreshConnection(_ connection: Connection) async {
        guard syncingConnectionID == nil else { return }
        syncingConnectionID = connection.id
        syncIssues[connection.id] = nil
        syncIssueMessages[connection.id] = nil
        lastSyncNotice = nil
        defer { syncingConnectionID = nil }
        do {
            let result = try await dependencies.bankSyncCoordinator.sync(connection, dependencies: dependencies)
            dependencies.changeTracker.markChanged()
            await loadConnections()
            lastSyncNotice = String(localized: "Sync fertig: \(result.importedCount) neu, \(result.updatedCount) aktualisiert.")
        } catch {
            let kind = healthEvaluator.classify(syncError: error, connection: connection)
            syncIssues[connection.id] = kind
            syncIssueMessages[connection.id] = Self.syncDisplayMessage(kind: kind, error: error)
        }
    }

    /// Nutzer-facing 3-Wege-Texte (keine Secrets, kein Provider-Jargon).
    static func syncDisplayMessage(kind: SyncFailureKind, error: Error) -> String {
        switch kind {
        case .transientRetry:
            if case BankProviderError.requestFailed(_, let status, _) = error {
                return String(localized: "Sync kurz gestört (HTTP \(status)). Bitte erneut versuchen. Die Verbindung bleibt bestehen.")
            }
            return String(localized: "Sync kurz gestört. Bitte erneut versuchen. Die Verbindung bleibt bestehen.")
        case .reauthRequired:
            return String(localized: "Zugang abgelaufen. Bitte jetzt erneuern (erneute Freigabe bei der Bank nötig).")
        case .blocked:
            return String(localized: "Zugriff blockiert oder widerrufen. Bitte neu verbinden. Bereits importierte Daten bleiben erhalten.")
        }
    }
}
