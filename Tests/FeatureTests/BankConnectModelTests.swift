import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("BankConnectModel")
struct BankConnectModelTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private struct StaticProviderFactory: BankProviderResolving {
        let provider: any BankDataProvider
        func makeBankDataProvider() -> any BankDataProvider { provider }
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
        let dependencies = try makeDependencies()
        let credentials = InMemoryEnableBankingCredentialStore(
            applicationID: "app-1",
            privateKeyPEM: "test-key"
        )
        let provider = MockBankDataProvider()
        provider.identifier = ConnectionProvider.enablebanking.rawValue
        provider.stubbedTransactions = [sampleTxn("EB1", "-25.00")]

        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: credentials,
            providerFactory: StaticProviderFactory(provider: provider)
        )
        await model.loadStoredCredentialsIfNeeded()
        #expect(model.phase == .institutions)

        await model.startConnection(for: provider.stubbedInstitutions[0])
        guard case .codeExchange(_, let name, let authURL) = model.phase else {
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
        let dependencies = try makeDependencies()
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
        let dependencies = try makeDependencies()
        let provider = MockBankDataProvider()
        provider.identifier = ConnectionProvider.enablebanking.rawValue
        provider.stubbedLinkedAccountIDs = []
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app-1", privateKeyPEM: "test-key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )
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
        let dependencies = try makeDependencies()
        let provider = MockBankDataProvider()
        provider.identifier = ConnectionProvider.enablebanking.rawValue
        provider.stubbedLinkedAccountIDs = []

        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app-1", privateKeyPEM: "test-key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )
        await model.startConnection(for: provider.stubbedInstitutions[0])
        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=\(model.pendingAuthorizationState ?? "")&code=abc")

        #expect(model.phase == .noAccounts(institutionName: "Sandbox Finance"))
        #expect(try await dependencies.connectionRepository.connections().isEmpty)
        #expect(try await dependencies.accountRepository.accounts().isEmpty)

        // Nach dem Verknüpfen: dieselbe Bank erneut freigeben.
        await model.retryAfterLinkingAccounts()
        guard case .codeExchange(_, let name, _) = model.phase else {
            Issue.record("Erwartet: Freigabe-Schritt, war \(model.phase)")
            return
        }
        #expect(name == "Sandbox Finance")
    }

    @Test("Nach einer Erneuerung beginnt der Abruf eine Woche vor dem letzten Abruf")
    func resumeStartAfterRenewal() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let last = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 9)))
        let expected = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 9)))
        #expect(BankConnectModel.resumeStart(afterLastSync: last, calendar: calendar) == expected)
        #expect(BankConnectModel.resumeStart(afterLastSync: nil, calendar: calendar) == nil)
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
        // Ohne Kontenzahl (andere Aufrufer) bleibt alles wie bisher.
        #expect(ConnectionStatusPresentation.label(for: connection, health: health) == "Verbunden")
    }

    /// Enable Banking: Redirect-URL ohne `code` → kontrollierter Fehler,
    /// kein stiller Abbruch (Rule 17).
    @Test("Enable Banking: Redirect-URL ohne Code → sichtbarer Fehler")
    func codeExchangeWithoutCodeFails() async throws {
        let dependencies = try makeDependencies()
        let credentials = InMemoryEnableBankingCredentialStore(
            applicationID: "app-1",
            privateKeyPEM: "test-key"
        )
        let provider = MockBankDataProvider()
        provider.identifier = ConnectionProvider.enablebanking.rawValue

        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: credentials,
            providerFactory: StaticProviderFactory(provider: provider)
        )
        await model.startConnection(for: provider.stubbedInstitutions[0])

        await model.finishWithRedirectURL("https://example.com/redirect?state=ohne-code")

        guard case .failed(let message, _) = model.phase else {
            Issue.record("Expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("code"))
        #expect(provider.fetchAccountDataCallCount == 0)
    }

    @Test("Eingefügte URL einer anderen Anmeldung wird abgelehnt")
    func pastedURLWithForeignStateIsRejected() async throws {
        let dependencies = try makeDependencies()
        let provider = MockBankDataProvider()
        provider.identifier = ConnectionProvider.enablebanking.rawValue
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: InMemoryEnableBankingCredentialStore(applicationID: "app-1", privateKeyPEM: "test-key"),
            providerFactory: StaticProviderFactory(provider: provider)
        )
        await model.startConnection(for: provider.stubbedInstitutions[0])

        await model.finishWithRedirectURL("https://enablebanking.com/redirect?state=fremd&code=abc")

        guard case .failed(let message, _) = model.phase else {
            Issue.record("Expected failed, got \(model.phase)")
            return
        }
        #expect(message.contains("gehört nicht zu dieser Anmeldung"))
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
        let dependencies = try makeDependencies()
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
        let dependencies = try makeDependencies()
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

        #expect(model.isRequestingOlderTransactions)
        #expect(model.historyRange == .oneYear)
        guard case .codeExchange(_, let institutionName, _) = model.phase else {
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

    @Test("Leere Zugangsdaten bleiben im Formular statt im Fehlerschritt; Zurück löscht die Erneuerung")
    func validationStaysInCredentialsAndBackClearsRenewal() async throws {
        let dependencies = try makeDependencies()
        let provider = MockBankDataProvider()
        let credentials = InMemoryEnableBankingCredentialStore(applicationID: nil, privateKeyPEM: nil)
        let model = BankConnectModel(
            dependencies: dependencies,
            enableBankingCredentialStore: credentials,
            providerFactory: StaticProviderFactory(provider: provider)
        )
        model.applicationIDInput = ""
        model.privateKeyInput = ""

        await model.saveCredentialsAndContinue()

        #expect(model.phase == .credentials)
        #expect(model.credentialsValidationMessage != nil)

        // Nach „Andere Bank wählen" ist keine Erneuerung mehr aktiv.
        model.chooseAnotherBank()
        #expect(model.renewalPurpose == nil)
        #expect(model.phase == .institutions)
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
        let displayName = "Gated"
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
        func createConnection(institutionID: String, redirectURL: URL?) async throws -> (connectionID: String, authorizationURL: URL?) {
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
        BankInstitution(id: "XX|\(name)", name: name, bic: nil, transactionTotalDays: nil)
    }

    /// Bankauswahl ohne Laden (Phase `.institutions`, Liste leer).
    private func makeInstitutionsModel(
        _ provider: GatedInstitutionsProvider,
        dependencies: AppDependencies? = nil
    ) throws -> BankConnectModel {
        let model = BankConnectModel(
            dependencies: try dependencies ?? makeDependencies(),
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
        let dependencies = try makeDependencies()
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
        let dependencies = try makeDependencies()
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
