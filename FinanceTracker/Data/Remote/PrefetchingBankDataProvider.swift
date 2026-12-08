import Foundation

/// Holt Status und Umsätze einer Verbindung im Voraus, damit beim
/// Sammelabruf alle Banken gleichzeitig antworten können.
///
/// Gemessen am 08.12.2026: Drei Banken brauchten nacheinander rund 13 s,
/// jede einzelne nur 2,6–5,3 s. Der Sammelabruf startet deshalb für jede
/// fällige Verbindung so einen Provider; `BankSyncService` verarbeitet die
/// Verbindungen danach wie bisher nacheinander und bekommt die Antworten
/// aus dem Vorabruf. Gespeichert wird also weiterhin eine Verbindung nach
/// der anderen. Innerhalb einer Bank laufen die Anfragen weiter
/// nacheinander, um deren Abruf-Grenzen nicht zu reizen.
///
/// Passt eine Anfrage nicht zum Vorabruf (anderes Konto, anderer Zeitraum,
/// etwa weil die Verbindung inzwischen abgerufen wurde), geht sie direkt an
/// die Bank. Fehler des Vorabrufs werden erst beim Abholen geworfen, genau
/// dort, wo sie ohne Vorabruf entstanden wären.
final class PrefetchingBankDataProvider: BankDataProvider {
    private struct Prefetched: Sendable {
        let status: Result<RemoteConnectionState, any Error>
        let accounts: [String: Result<RemoteBankAccountData, any Error>]
    }

    private let base: any BankDataProvider
    private let providerConnectionID: String
    private let dateFrom: Date?
    private let prefetch: Task<Prefetched, Never>

    init(base: any BankDataProvider, providerConnectionID: String, dateFrom: Date?) {
        self.base = base
        self.providerConnectionID = providerConnectionID
        self.dateFrom = dateFrom
        self.prefetch = Task {
            let status: RemoteConnectionState
            do {
                status = try await base.connectionStatus(connectionID: providerConnectionID)
            } catch {
                return Prefetched(status: .failure(error), accounts: [:])
            }
            var accounts: [String: Result<RemoteBankAccountData, any Error>] = [:]
            if status.authorization == .ready {
                for accountID in status.linkedAccountIDs {
                    if Task.isCancelled { break }
                    do {
                        accounts[accountID] = .success(try await base.fetchAccountData(accountID: accountID, dateFrom: dateFrom))
                    } catch {
                        // Der Abruf bricht beim ersten Fehler ohnehin ab.
                        accounts[accountID] = .failure(error)
                        break
                    }
                }
            }
            return Prefetched(status: .success(status), accounts: accounts)
        }
    }

    deinit {
        prefetch.cancel()
    }

    var identifier: String { base.identifier }
    var displayName: String { base.displayName }

    func connectionStatus(connectionID: String) async throws -> RemoteConnectionState {
        guard connectionID == providerConnectionID else {
            return try await base.connectionStatus(connectionID: connectionID)
        }
        return try await prefetch.value.status.get()
    }

    func fetchAccountData(accountID: String, dateFrom requestedFrom: Date?) async throws -> RemoteBankAccountData {
        if requestedFrom == dateFrom, let result = await prefetch.value.accounts[accountID] {
            return try result.get()
        }
        return try await base.fetchAccountData(accountID: accountID, dateFrom: requestedFrom)
    }

    func institutions(country: String) async throws -> [BankInstitution] {
        try await base.institutions(country: country)
    }

    func createConnection(institutionID: String, redirectURL: URL?) async throws -> (connectionID: String, authorizationURL: URL?) {
        try await base.createConnection(institutionID: institutionID, redirectURL: redirectURL)
    }

    func createConnection(institutionID: String, redirectURL: URL?, state: String) async throws -> (connectionID: String, authorizationURL: URL?) {
        try await base.createConnection(institutionID: institutionID, redirectURL: redirectURL, state: state)
    }

    func authorizeSession(code: String) async throws -> String {
        try await base.authorizeSession(code: code)
    }

    func institutionDisplayName(forInstitutionID institutionID: String) -> String? {
        base.institutionDisplayName(forInstitutionID: institutionID)
    }
}
