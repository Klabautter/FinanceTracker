import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("BankConnectModel")
struct BankConnectModelTests {
    /// Enable Banking mit hinterlegten Zugangsdaten und Mock-Anbieter; die
    /// Antworten setzt der Test danach am Provider.
    private func makeMockSetup() throws -> (
        dependencies: AppDependencies, provider: MockBankDataProvider, model: BankConnectModel
    ) {
        let dependencies = try AppDependencies.inMemory()
        let provider = MockBankDataProvider()
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app-1", privateKeyPEM: "test-key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )
        return (dependencies, provider, model)
    }

    private func sampleTxn(_ id: String, _ amount: String) -> RemoteBankTransaction {
        RemoteBankTransaction(
            externalID: id,
            state: .booked,
            amount: Money(amount: Decimal(string: amount)!, currency: .eur),
            bookingDate: Date(timeIntervalSince1970: 1_770_000_000),
            valueDate: nil,
            creditorName: "REWE MARKT",
            debtorName: nil,
            remittanceInformation: "Einkauf"
        )
    }

    /// Enable-Banking-Code-Flow: startConnection → .codeExchange-Phase →
    /// Redirect-URL einfügen → Session → Sync (der produktive Weg).
    @Test("Enable Banking: Code-Exchange finalisiert die Verbindung und synchronisiert genau einmal")
    func enableBankingCodeExchangeFlow() async throws {
        let (dependencies, provider, model) = try makeMockSetup()
        provider.stubbedTransactions = [sampleTxn("EB1", "-25.00")]

        await model.loadStoredCredentialsIfNeeded()
        #expect(model.phase == .institutions)

        await model.startConnection(for: provider.stubbedInstitutions[0])
        guard case .codeExchange(let name, let authURL) = model.phase else {
            Issue.record("Expected codeExchange, got \(model.phase)")
            return
        }
        #expect(name == "Sandbox Finance")
        #expect(authURL != nil)

        await model.finishWithRedirectURL("https://example.com/redirect?state=\(model.pendingAuthorizationState ?? "")&code=abc123")

        guard case .success(let accountsCreated) = model.phase else {
            Issue.record("Expected success, got \(model.phase)")
            return
        }
        #expect(accountsCreated == 1)
        #expect(provider.fetchAccountDataCallCount == 1)

        // Connection muss dem Enable-Banking-Provider zugeordnet sein.
        let connections = try await dependencies.connectionRepository.connections()
        #expect(connections.first?.provider == .enablebanking)
        #expect(try await dependencies.importBatchRepository.batches().count == 1)
        #expect(try await dependencies.transactionRepository.count() == 1)
    }

    @Test("App-Rücksprung wird nur genutzt, wenn er in der Anwendung eingetragen ist")
    func appRedirectOnlyWhenRegistered() throws {
        let dependencies = try AppDependencies.inMemory()
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app-1", privateKeyPEM: "test-key")
        )
        let without = BankApplicationInfo(name: "A", environment: .production, isActive: true,
                                          redirectURLs: ["https://enablebanking.com/redirect"], countries: ["DE"])
        model.adoptAppRedirectIfRegistered(without)
        #expect(!model.usesAppRedirect)
        let with = BankApplicationInfo(name: "A", environment: .production, isActive: true,
                                       redirectURLs: ["https://enablebanking.com/redirect", EnableBankingProviderFactory.appRedirectURL],
                                       countries: ["DE"])
        model.adoptAppRedirectIfRegistered(with)
        #expect(model.usesAppRedirect)
    }

    @Test("Rücksprung-Adresse der App schließt die Anmeldung ab wie eine eingefügte")
    func incomingAppURLFinishesAuthorization() async throws {
        let (_, provider, model) = try makeMockSetup()
        provider.stubbedLinkedAccountIDs = []
        // Ohne laufende Anmeldung passiert nichts.
        await model.handleIncomingURL(URL(string: "financetracker://bank-callback?code=abc")!)
        #expect(model.phase != .noAccounts(institutionName: "Sandbox Finance"))

        await model.startConnection(for: provider.stubbedInstitutions[0])
        await model.handleIncomingURL(URL(string: "https://example.com/?code=abc")!)
        guard case .codeExchange = model.phase else {
            Issue.record("Fremde Adresse darf die Anmeldung nicht abschließen")
            return
        }
        // Eine Rückkehr mit fremdem oder fehlendem state gehört nicht zu
        // dieser Anmeldung: sie wird ignoriert, die Anmeldung bleibt offen.
        await model.handleIncomingURL(URL(string: "financetracker://bank-callback?state=x&code=abc")!)
        await model.handleIncomingURL(URL(string: "financetracker://bank-callback?code=abc")!)
        guard case .codeExchange = model.phase else {
            Issue.record("Rückkehr mit fremdem state darf die Anmeldung nicht abschließen")
            return
        }
        let state = try #require(model.pendingAuthorizationState)
        await model.handleIncomingURL(URL(string: "financetracker://bank-callback?state=\(state)&code=abc")!)
        #expect(model.phase == .noAccounts(institutionName: "Sandbox Finance"))
        #expect(model.pendingAuthorizationState == nil)
    }

    /// Eingeschränkte Enable-Banking-Anwendung, Bank nicht im Control Panel
    /// verknüpft: Die Session hat keine Konten. Keine leere „Verbunden“-
    /// Verbindung, sondern eine erklärte Seite mit „Erneut verbinden“.
    @Test("Enable Banking: Freigabe ohne Konten verwirft die Verbindung und erklärt das Verknüpfen")
    func enableBankingWithoutLinkedAccounts() async throws {
        let (dependencies, provider, model) = try makeMockSetup()
        provider.stubbedLinkedAccountIDs = []

        await model.startConnection(for: provider.stubbedInstitutions[0])
        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=\(model.pendingAuthorizationState ?? "")&code=abc")

        #expect(model.phase == .noAccounts(institutionName: "Sandbox Finance"))
        #expect(try await dependencies.connectionRepository.connections().isEmpty)
        #expect(try await dependencies.accountRepository.accounts().isEmpty)

        // Nach dem Verknüpfen: dieselbe Bank erneut freigeben.
        await model.retryAfterLinkingAccounts()
        guard case .codeExchange(let name, _) = model.phase else {
            Issue.record("Erwartet: Freigabe-Schritt, war \(model.phase)")
            return
        }
        #expect(name == "Sandbox Finance")
    }

    @Test("Nach einer Erneuerung beginnt der Abruf eine Woche vor dem letzten Abruf")
    func resumeStartAfterRenewal() throws {
        let calendar = Calendar.berlin
        let last = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 9)))
        let expected = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 9)))
        #expect(BankSyncService.overlapStart(afterLastSync: last, calendar: calendar) == expected)
        #expect(BankSyncService.overlapStart(afterLastSync: nil, calendar: calendar) == nil)
    }

    @Test("Aktive Verbindung ohne Konten heißt nicht „Verbunden“ und verlangt Neu verbinden")
    func connectionWithoutAccountsIsNotConnected() {
        let connection = Connection(
            id: UUID(),
            userID: UUID(),
            provider: .enablebanking,
            providerConnectionID: "s",
            institutionID: "LT|Revolut",
            status: .active,
            consentExpiresAt: Date().addingTimeInterval(90 * 86_400),
            lastSuccessfulSyncAt: Date(),
            createdAt: Date(),
            updatedAt: Date()
        )
        let health = ConnectionHealthEvaluator().health(for: connection, now: Date())
        #expect(ConnectionStatusPresentation.label(for: connection, health: health, accountCount: 0) == "Keine Konten freigegeben")
        #expect(ConnectionStatusPresentation.needsReconnect(connection, health: health, accountCount: 0))
        #expect(ConnectionStatusPresentation.label(for: connection, health: health, accountCount: 2) == "Verbunden")
        #expect(!ConnectionStatusPresentation.needsReconnect(connection, health: health, accountCount: 2))
    }

    private func storedConnection(
        institutionID: String = "DE|VR Bank Beispiel", createdAt: Date = Date(), consentExpiresAt: Date? = nil
    ) -> Connection {
        Connection(
            id: UUID(),
            userID: UUID(),
            provider: .enablebanking,
            providerConnectionID: "old-session",
            institutionID: institutionID,
            status: .active,
            consentExpiresAt: consentExpiresAt,
            lastSuccessfulSyncAt: Date(),
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    @Test("Der Verbindungsdialog zeigt eine Verbindung ohne Konten wie die Kontenseite")
    func dialogStatusCountsAccounts() async throws {
        let (dependencies, _, model) = try makeMockSetup()
        let empty = storedConnection()
        let used = storedConnection(institutionID: "DE|DKB")
        try await dependencies.connectionRepository.upsert([empty, used])
        try await dependencies.accountRepository.upsert([
            Account(connectionID: used.id, name: "DKB", type: .checking, currency: .eur, source: .openBanking)
        ])

        await model.loadConnections()

        #expect(model.statusLabel(for: empty) == "Keine Konten freigegeben")
        #expect(model.needsReconnect(empty))
        #expect(model.statusLabel(for: used) == "Verbunden")
        #expect(!model.needsReconnect(used))
    }

    /// Kennt die Anwendung und scheitert auf Wunsch beim ersten Abruf.
    private final class RenewalProvider: BankDataProviderStub, BankApplicationInfoProviding, @unchecked Sendable {
        let identifier = ConnectionProvider.enablebanking.rawValue
        var failsFetching = false
        private(set) var calls: [String] = []

        func applicationInfo() async throws -> BankApplicationInfo {
            calls.append("application")
            return BankApplicationInfo(name: "A", environment: .production, isActive: true, redirectURLs: [], countries: ["DE"])
        }
        func createConnection(institutionID: String, redirectURL: URL?, state: String) async throws -> (connectionID: String, authorizationURL: URL?) {
            calls.append("connect")
            return ("pending", nil)
        }
        func authorizeSession(code: String) async throws -> String { "new-session" }
        func connectionStatus(connectionID: String) async throws -> RemoteConnectionState {
            RemoteConnectionState(linkedAccountIDs: ["acc-1"], authorization: .ready)
        }
        func fetchAccountData(accountID: String, dateFrom: Date?) async throws -> RemoteBankAccountData {
            if failsFetching { throw BankProviderError.requestFailed(endpoint: "x", status: 503, body: nil) }
            return RemoteBankAccountData(
                account: RemoteBankAccount(id: "acc-1", providerAccountID: "acc-1", ownerName: nil, maskedIBAN: nil, currency: .eur),
                transactions: [],
                balance: nil
            )
        }
    }

    @Test("Erneuern prüft die Anwendung vor der Freigabe wie eine erste Verbindung")
    func renewalChecksApplicationFirst() async throws {
        let provider = RenewalProvider()
        let model = BankConnectModel(
            dependencies: try AppDependencies.inMemory(),
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app", privateKeyPEM: "key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )

        await model.reauthorize(storedConnection())

        #expect(provider.calls == ["application", "connect"])
        #expect(model.renewalPurpose == .reauthorize)
    }

    @Test("Scheitert der erste Abruf nach dem Erneuern, löst der nächste Abruf die alte Verbindung ab")
    func laterSyncRemovesSupersededConnection() async throws {
        let provider = RenewalProvider()
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container, baseCurrency: .eur, bankProviderFactory: StaticProviderFactory(provider: provider)
        )
        let day: TimeInterval = 86_400
        let old = storedConnection(createdAt: Date(timeIntervalSinceNow: -100 * day), consentExpiresAt: Date(timeIntervalSinceNow: -day))
        // Andere Anmeldung bei einer anderen Bank, ohne Konten: bleibt.
        let other = storedConnection(institutionID: "DE|DKB", createdAt: old.createdAt, consentExpiresAt: Date(timeIntervalSinceNow: 90 * day))
        try await dependencies.connectionRepository.upsert([old, other])
        let account = Account(
            connectionID: old.id, name: "Giro", type: .checking, currency: .eur, providerAccountID: "acc-1", source: .openBanking
        )
        try await dependencies.accountRepository.upsert([account])
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app", privateKeyPEM: "key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )

        provider.failsFetching = true
        await model.reauthorize(old)
        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=\(model.pendingAuthorizationState ?? "")&code=abc")
        guard case .failed = model.phase else {
            Issue.record("Erwartet: Fehler, war \(model.phase)")
            return
        }
        // Solange die Konten noch an ihr hängen, bleibt die alte Verbindung.
        #expect(try await dependencies.connectionRepository.connection(id: old.id) != nil)

        provider.failsFetching = false
        let summary = try #require(await dependencies.bankSyncCoordinator.syncAll(trigger: .manual, dependencies: dependencies))

        #expect(try await dependencies.connectionRepository.connection(id: old.id) == nil)
        #expect(try await dependencies.connectionRepository.connection(id: other.id) != nil)
        let moved = try #require(try await dependencies.accountRepository.account(id: account.id))
        #expect(moved.connectionID != nil && moved.connectionID != old.id)
        #expect(summary.reauthorizations.isEmpty)
    }

    @Test("Gelingt das Trennen im zweiten Anlauf, verschwindet der Fehler")
    func disconnectErrorClearsAfterSuccess() async throws {
        let base = try AppDependencies.inMemory()
        let repository = FailableConnectionRepository(base: base.connectionRepository, failing: [.disconnect])
        let first = storedConnection()
        try await repository.upsert([first, storedConnection(institutionID: "DE|DKB")])
        let model = BankConnectModel(
            dependencies: base.replacing(connections: repository),
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app", privateKeyPEM: "key"),
            providerFactory: StaticProviderFactory(provider: MockBankDataProvider())
        )
        await model.disconnect(first)
        #expect(model.connectionsActionError != nil)
        #expect(model.lastSyncNotice == nil)

        await repository.setFailing([])
        await model.disconnect(first)

        #expect(model.connectionsActionError == nil)
        #expect(model.lastSyncNotice != nil)
    }

    @Test("Jede Anmeldung beginnt ohne die eingefügte Adresse und den Zeitraum der vorigen")
    func newAttemptStartsClean() async throws {
        let (_, provider, model) = try makeMockSetup()
        await model.requestOlderTransactions(for: storedConnection())
        #expect(model.historyRange == .oneYear)
        model.redirectURLInput = "https://enablebanking.com/redirect?state=fremd&code=alt"
        await model.finishWithRedirectURL(model.redirectURLInput)
        #expect(model.addressProblem != nil)

        await model.startConnection(for: provider.stubbedInstitutions[0])

        #expect(model.redirectURLInput.isEmpty)
        #expect(model.addressProblem == nil)
        #expect(model.historyRange == .bankDefault)
        #expect(model.renewalPurpose == nil)
    }

    @Test("Falsche Adresse eingefügt: Hinweis am Feld, die Anmeldung bleibt offen und gelingt danach", arguments: [
        "https://example.com/redirect?state=ohne-code", "https://enablebanking.com/redirect?state=fremd&code=abc", "kein Link"
    ])
    func wrongAddressKeepsSignInOpen(address: String) async throws {
        let (_, provider, model) = try makeMockSetup()
        await model.startConnection(for: provider.stubbedInstitutions[0])
        let state = try #require(model.pendingAuthorizationState)

        model.redirectURLInput = address
        await model.finishWithRedirectURL(model.redirectURLInput)
        guard case .codeExchange = model.phase else {
            Issue.record("Erwartet: Freigabe-Schritt, war \(model.phase)")
            return
        }
        #expect(model.addressProblem != nil)
        #expect(model.pendingAuthorizationState == state)
        #expect(provider.fetchAccountDataCallCount == 0)

        model.redirectURLInput = "https://enablebanking.com/redirect?state=\(state)&code=abc"
        #expect(model.addressProblem == nil)
        await model.finishWithRedirectURL(model.redirectURLInput)
        guard case .success = model.phase else {
            Issue.record("Erwartet: Erfolg, war \(model.phase)")
            return
        }
    }

    @Test("Lehnt die Bank ab, endet die Anmeldung mit einer Meldung")
    func refusedByBankEndsSignIn() async throws {
        let (_, provider, model) = try makeMockSetup()
        await model.startConnection(for: provider.stubbedInstitutions[0])

        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=\(model.pendingAuthorizationState ?? "")&error=access_denied")

        guard case .failed(let message, _) = model.phase else {
            Issue.record("Expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("nicht freigegeben"))
        #expect(provider.fetchAccountDataCallCount == 0)
    }

    @Test("Vorabprüfung: Sandbox, inaktiv und fehlende Redirect-URL werden benannt")
    func applicationWarnings() {
        let production = BankApplicationInfo(name: "Prod", environment: .production, isActive: true, redirectURLs: ["https://enablebanking.com/redirect"], countries: ["DE"])
        #expect(BankConnectModel.applicationWarnings(production, redirectURL: "https://enablebanking.com/redirect").isEmpty)
        // Nach einer Freigabe steht die Rücksprung-URL samt state/code im Feld.
        #expect(BankConnectModel.applicationWarnings(production, redirectURL: "https://enablebanking.com/redirect?state=A&code=B").isEmpty)
        #expect(BankConnectModel.applicationWarnings(production, redirectURL: "https://example.com/callback?code=B").count == 1)

        let sandbox = BankApplicationInfo(name: "Test", environment: .sandbox, isActive: false, redirectURLs: [], countries: [])
        let warnings = BankConnectModel.applicationWarnings(sandbox, redirectURL: "https://enablebanking.com/redirect")
        #expect(warnings.count == 3)
        #expect(warnings[0].contains("Sandbox"))
        #expect(warnings[1].contains("inaktiv"))
        #expect(warnings[2].contains("Redirect-URL"))

        let failure = BankConnectModel.applicationCheckFailureMessage(BankProviderError.requestFailed(endpoint: "/application", status: 401, body: nil))
        #expect(failure.contains("HTTP 401"))
    }

    @Test("Credential-Löschung leert Enable-Banking-Schlüssel und setzt zurück auf Zugangsdaten")
    func credentialDeletionClearsCredentials() throws {
        let dependencies = try AppDependencies.inMemory()
        let enableBanking = InMemoryEnableBankingCredentialStore(
            applicationID: "existing-app",
            privateKeyPEM: "existing-pem"
        )
        let provider = MockBankDataProvider()
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: enableBanking,
            providerFactory: StaticProviderFactory(provider: provider)
        )

        model.deleteCredentials()

        #expect(enableBanking.readApplicationID() == nil)
        #expect(enableBanking.readPrivateKey() == nil)
        #expect(model.phase == .credentials)
    }

    @Test("Ältere Umsätze anfragen: neue Freigabe mit einem Jahr, alte leere Verbindung wird entfernt")
    func requestOlderTransactions() async throws {
        let dependencies = try AppDependencies.inMemory()
        let provider = MockBankDataProvider()
        provider.stubbedTransactions = [sampleTxn("S1", "-20.00")]
        let old = Connection(
            id: UUID(),
            userID: UUID(),
            provider: .enablebanking,
            providerConnectionID: "old-session",
            institutionID: "DE|VR Bank Beispiel",
            status: .active,
            consentExpiresAt: nil,
            lastSuccessfulSyncAt: Date(),
            createdAt: Date(),
            updatedAt: Date()
        )
        try await dependencies.connectionRepository.upsert([old])

        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app", privateKeyPEM: "key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )
        await model.requestOlderTransactions(for: old)

        #expect(model.renewalPurpose == .olderTransactions)
        #expect(model.historyRange == .oneYear)
        guard case .codeExchange(let institutionName, _) = model.phase else {
            Issue.record("Erwartet: Freigabe-Schritt, war \(model.phase)")
            return
        }
        #expect(institutionName == "VR Bank Beispiel")

        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=\(model.pendingAuthorizationState ?? "")&code=abc")
        guard case .success = model.phase else {
            Issue.record("Erwartet: Erfolg, war \(model.phase)")
            return
        }
        #expect(provider.lastRequestedDateFrom != .some(nil))
        #expect(model.historyNotice != nil)

        let connections = try await dependencies.connectionRepository.connections()
        #expect(connections.count == 1)
        #expect(connections.first?.id != old.id)
        #expect(connections.first?.institutionID == "DE|VR Bank Beispiel")
    }

    @Test("Leere Zugangsdaten bleiben im Formular statt im Fehlerschritt")
    func validationStaysInCredentials() async throws {
        let dependencies = try AppDependencies.inMemory()
        let provider = MockBankDataProvider()
        let credentials = InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil)
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: credentials,
            providerFactory: StaticProviderFactory(provider: provider)
        )
        model.credentialsForm.applicationID = ""
        model.credentialsForm.privateKey = ""

        await model.saveCredentialsAndContinue()

        #expect(model.phase == .credentials)
        #expect(model.credentialsForm.validationMessage != nil)
    }

    // MARK: - Bankliste: Request-Identität

    /// Jede Bankliste-Anfrage wartet, bis der Test sie per Index auflöst;
    /// so lassen sich verspätete Antworten in beliebiger Reihenfolge spielen.
    private final class GatedInstitutionsProvider: BankDataProvider, @unchecked Sendable {
        private struct Call {
            let country: String
            let continuation: CheckedContinuation<[BankInstitution], any Error>
        }

        let identifier = ConnectionProvider.enablebanking.rawValue
        private let lock = NSLock()
        private var calls: [Call] = []

        var callCount: Int { lock.withLock { calls.count } }
        func country(ofCall index: Int) -> String { lock.withLock { calls[index].country } }

        func resolve(_ index: Int, with result: Result<[BankInstitution], any Error>) {
            let continuation = lock.withLock { calls[index].continuation }
            continuation.resume(with: result)
        }

        func institutions(country: String) async throws -> [BankInstitution] {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { calls.append(Call(country: country, continuation: continuation)) }
            }
        }
        func createConnection(institutionID: String, redirectURL: URL?, state: String) async throws -> (connectionID: String, authorizationURL: URL?) {
            throw URLError(.notConnectedToInternet)
        }
        func connectionStatus(connectionID: String) async throws -> RemoteConnectionState {
            throw URLError(.notConnectedToInternet)
        }
        func fetchAccountData(accountID: String, dateFrom: Date?) async throws -> RemoteBankAccountData {
            throw URLError(.notConnectedToInternet)
        }
        func authorizeSession(code: String) async throws -> String { throw URLError(.notConnectedToInternet) }
    }

    private func institution(_ name: String) -> BankInstitution {
        BankInstitution(id: "XX|\(name)", name: name)
    }

    /// Bankauswahl ohne Laden (Phase `.institutions`, Liste leer).
    private func makeInstitutionsModel(
        _ provider: GatedInstitutionsProvider,
        dependencies: AppDependencies? = nil
    ) throws -> BankConnectModel {
        let model = BankConnectModel(
            dependencies: try dependencies ?? AppDependencies.inMemory(),
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil),
            providerFactory: StaticProviderFactory(provider: provider)
        )
        model.chooseAnotherBank()
        #expect(model.phase == .institutions)
        #expect(model.institutionsLoadState == .idle)
        return model
    }

    /// Wartet bedingungsgesteuert (kein Timing), bis die Anfragen beim Provider liegen.
    private func waitForCalls(_ count: Int, on provider: GatedInstitutionsProvider) async throws {
        var spins = 0
        while provider.callCount < count, spins < 100_000 {
            await Task.yield()
            spins += 1
        }
        try #require(provider.callCount == count)
    }

    @Test("Bankliste DE → AT → DE: verspätete alte Antworten überschreiben weder Liste noch Spinner")
    func staleInstitutionResponsesAreIgnoredAcrossCountrySwitches() async throws {
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider)

        let first = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        let toAustria = Task { await model.selectCountry("AT") }
        try await waitForCalls(2, on: provider)
        let backToGermany = Task { await model.selectCountry("DE") }
        try await waitForCalls(3, on: provider)
        #expect(provider.country(ofCall: 0) == "DE")
        #expect(provider.country(ofCall: 1) == "AT")
        #expect(provider.country(ofCall: 2) == "DE")

        // Alte DE-Antwort trägt dasselbe Land wie die aktuelle Anfrage.
        provider.resolve(0, with: .success([institution("DE alt")]))
        await first.value
        #expect(model.institutions.isEmpty)
        #expect(model.isLoadingInstitutions)

        provider.resolve(1, with: .success([institution("AT")]))
        await toAustria.value
        #expect(model.institutions.isEmpty)
        #expect(model.isLoadingInstitutions)

        provider.resolve(2, with: .success([institution("DE neu")]))
        await backToGermany.value
        #expect(model.institutions.map(\.name) == ["DE neu"])
        #expect(model.institutionsLoadState == .loaded)
        #expect(model.phase == .institutions)
    }

    @Test("Bankliste: ein alter Fehler verdeckt die neue Auswahl nicht, auch wenn sie leer ist")
    func staleInstitutionFailureDoesNotReplaceNewEmptyList() async throws {
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider)

        let first = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        let toAustria = Task { await model.selectCountry("AT") }
        try await waitForCalls(2, on: provider)

        provider.resolve(0, with: .failure(URLError(.notConnectedToInternet)))
        await first.value
        #expect(model.phase == .institutions)
        #expect(model.isLoadingInstitutions)

        provider.resolve(1, with: .success([]))
        await toAustria.value
        #expect(model.phase == .institutions)
        #expect(model.institutions.isEmpty)
        #expect(model.institutionsLoadState == .loaded)
    }

    @Test("Bankliste: Cache-Treffer des neuen Landes bleibt gegen die verspätete alte Antwort bestehen")
    func cachedNewCountryWinsOverLateOldResponse() async throws {
        let dependencies = try AppDependencies.inMemory()
        await dependencies.bankInstitutionCache.store(
            [institution("AT Cache")],
            provider: ConnectionProvider.enablebanking.rawValue,
            country: "AT"
        )
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider, dependencies: dependencies)

        let first = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        #expect(model.isLoadingInstitutions)

        await model.selectCountry("AT")
        #expect(model.institutions.map(\.name) == ["AT Cache"])
        #expect(model.institutionsLoadState == .loaded)

        provider.resolve(0, with: .success([institution("DE spät")]))
        await first.value
        #expect(model.institutions.map(\.name) == ["AT Cache"])
        #expect(model.institutionsLoadState == .loaded)
        #expect(provider.callCount == 1)
    }

    @Test("Die ältere Antwort darf auch im Cache keine neuere Bankliste ersetzen")
    func newestInstitutionResponseStaysCached() async throws {
        let dependencies = try AppDependencies.inMemory()
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider, dependencies: dependencies)
        let first = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        let second = Task { await model.loadInstitutions() }
        try await waitForCalls(2, on: provider)
        provider.resolve(1, with: .success([institution("Aktuell")]))
        await second.value
        provider.resolve(0, with: .success([institution("Veraltet")]))
        await first.value
        let cached = await dependencies.bankInstitutionCache.institutions(provider: provider.identifier, country: "DE")
        #expect(cached?.map(\.name) == ["Aktuell"])
        #expect(model.institutions.map(\.name) == ["Aktuell"])
    }

    @Test("Bankliste: Abbruch ist kein Ladefehler und beendet den Spinner")
    func cancelledInstitutionLoadEndsSpinnerWithoutFailure() async throws {
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider)

        let load = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        #expect(model.isLoadingInstitutions)

        load.cancel()
        provider.resolve(0, with: .failure(CancellationError()))
        await load.value
        #expect(model.institutionsLoadState == .idle)
        #expect(!model.isLoadingInstitutions)
        #expect(model.phase == .institutions)
        let ignoredCancellation = Task { await model.loadInstitutions() }
        try await waitForCalls(2, on: provider)
        ignoredCancellation.cancel()
        provider.resolve(1, with: .success([institution("Abgebrochen")]))
        await ignoredCancellation.value
        #expect(model.institutionsLoadState == .idle)
        #expect(model.institutions.isEmpty)
    }

    @Test("Bankliste: Zugangsdaten löschen verwirft die laufende Anfrage samt Fehler und Liste")
    func deletingCredentialsDiscardsPendingInstitutionLoad() async throws {
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider)

        let failing = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        model.deleteCredentials()
        #expect(model.phase == .credentials)
        #expect(!model.isLoadingInstitutions)

        provider.resolve(0, with: .failure(URLError(.notConnectedToInternet)))
        await failing.value
        #expect(model.phase == .credentials)
        #expect(model.institutionsLoadState == .idle)

        model.chooseAnotherBank()
        let succeeding = Task { await model.loadInstitutions() }
        try await waitForCalls(2, on: provider)
        model.deleteCredentials()
        provider.resolve(1, with: .success([institution("Spät")]))
        await succeeding.value
        #expect(model.phase == .credentials)
        #expect(model.institutions.isEmpty)
    }

    @Test("Bankliste: Fehler während einer Anmeldung überschreibt deren Schritt nicht; Zurück zeigt ihn")
    func institutionFailureDuringConnectionSurfacesOnBack() async throws {
        let provider = GatedInstitutionsProvider()
        let model = try makeInstitutionsModel(provider)

        let load = Task { await model.loadInstitutions() }
        try await waitForCalls(1, on: provider)
        await model.startConnection(for: institution("Bank"))
        let connectionFailure = String(localized: "Die Verbindung zur Bank konnte nicht initialisiert werden.")
        #expect(model.phase == .failed(connectionFailure))

        provider.resolve(0, with: .failure(URLError(.notConnectedToInternet)))
        await load.value
        #expect(model.phase == .failed(connectionFailure))
        let listFailure = String(localized: "Die Banken konnten nicht geladen werden. Prüfe die Internetverbindung.")
        #expect(model.institutionsLoadState == .failed(listFailure))

        // Zurück zur leeren Auswahl: derselbe Fehlerschritt wie beim Laden,
        // „Erneut versuchen“ lädt neu.
        model.chooseAnotherBank()
        #expect(model.phase == .failed(listFailure))
        let retry = Task { await model.retryAfterFailure() }
        try await waitForCalls(2, on: provider)
        #expect(model.phase == .institutions)
        #expect(model.isLoadingInstitutions)
        provider.resolve(1, with: .success([institution("Neu")]))
        await retry.value
        #expect(model.institutions.map(\.name) == ["Neu"])
        #expect(model.institutionsLoadState == .loaded)
    }
}
