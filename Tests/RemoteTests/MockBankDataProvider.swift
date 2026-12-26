import Foundation

@testable import FinanceTracker

final class MockBankDataProvider: BankDataProvider, @unchecked Sendable {
    var identifier: String = ConnectionProvider.enablebanking.rawValue

    var stubbedInstitutions: [BankInstitution] = [
        BankInstitution(id: "SANDBOXFINANCE_SFIN000033", name: "Sandbox Finance")
    ]

    var stubbedLinkedAccountIDs: [String] = ["acc-1"]
    var stubbedAuthorization: BankAuthorizationState = .ready
    var stubbedRemoteAccounts: [RemoteBankAccount] = [RemoteBankAccount(
        id: "acc-1",
        providerAccountID: "acc-1",
        ownerName: "Test User",
        maskedIBAN: "•••• 4821",
        currency: .eur
    )]
    private(set) var fetchAccountDataCallCount = 0

    var stubbedTransactions: [RemoteBankTransaction] = []
    var stubbedBalance: Money?
    /// Konten, deren Abruf scheitert.
    var failingAccountIDs: Set<String> = []

    func institutions(country: String) async throws -> [BankInstitution] {
        stubbedInstitutions
    }

    func createConnection(institutionID: String, redirectURL: URL?, state: String) async throws -> (connectionID: String, authorizationURL: URL?) {
        ("mock-requisition-1", URL(string: "https://ob.mock/auth"))
    }

    func connectionStatus(connectionID: String) async throws -> RemoteConnectionState {
        RemoteConnectionState(
            linkedAccountIDs: stubbedLinkedAccountIDs,
            authorization: stubbedAuthorization
        )
    }

    func authorizeSession(code: String) async throws -> String {
        "mock-session-1"
    }

    /// Zuletzt angefragtes Startdatum (für Tests des Abrufzeitraums).
    private(set) var lastRequestedDateFrom: Date??

    func fetchAccountData(accountID: String, dateFrom: Date?) async throws -> RemoteBankAccountData {
        lastRequestedDateFrom = .some(dateFrom)
        fetchAccountDataCallCount += 1
        if failingAccountIDs.contains(accountID) { throw BankProviderError.invalidResponse(endpoint: "/transactions") }
        let account = stubbedRemoteAccounts.first { $0.id == accountID }
            ?? RemoteBankAccount(
                id: accountID,
                providerAccountID: accountID,
                ownerName: nil,
                maskedIBAN: nil,
                currency: .eur
            )
        return RemoteBankAccountData(account: account, transactions: stubbedTransactions, balance: stubbedBalance)
    }
}
