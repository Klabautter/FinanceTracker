import Foundation

@testable import FinanceTracker

/// Feste Live-Kurse ohne Netzwerk.
struct FixedRates: FXRateProvider {
    var eurPerUnit: [CurrencyCode: Decimal] = [.usd: Decimal(9) / 10]

    func snapshot() async -> FXRateSnapshot {
        FXRateSnapshot(eurPerUnit: eurPerUnit, source: .live)
    }
}

/// Liefert für jede Verbindung denselben Anbieter.
struct StaticProviderFactory: BankProviderResolving {
    let provider: any BankDataProvider
    func makeBankDataProvider() -> any BankDataProvider { provider }
}

/// Ein Anbieter, der jeden Aufruf ablehnt, den der Test nicht selbst festlegt.
protocol BankDataProviderStub: BankDataProvider {}

extension BankDataProviderStub {
    func institutions(country: String) async throws -> [BankInstitution] { throw BankProviderError.missingCredentials }
    func createConnection(institutionID: String, redirectURL: URL?, state: String) async throws -> (connectionID: String, authorizationURL: URL?) {
        throw BankProviderError.missingCredentials
    }
    func connectionStatus(connectionID: String) async throws -> RemoteConnectionState { throw BankProviderError.missingCredentials }
    func fetchAccountData(accountID: String, dateFrom: Date?) async throws -> RemoteBankAccountData { throw BankProviderError.missingCredentials }
    func authorizeSession(code: String) async throws -> String { throw BankProviderError.missingCredentials }
}

/// Reicht die Pflichtmethoden an `base` weiter; ein Test-Double legt nur fest,
/// was es zählt, anhält oder scheitern lässt.
protocol ForwardingTransactionRepository: TransactionRepository {
    var base: any TransactionRepository { get }
}

extension ForwardingTransactionRepository {
    func transactionPage(matching query: TransactionQuery, sort: TransactionSortOrder, offset: Int, limit: Int) async throws -> TransactionPage {
        try await base.transactionPage(matching: query, sort: sort, offset: offset, limit: limit)
    }
    func transactions(matching query: TransactionQuery) async throws -> [Transaction] { try await base.transactions(matching: query) }
    func transactions(accountID: UUID, source: TransactionSource) async throws -> [Transaction] {
        try await base.transactions(accountID: accountID, source: source)
    }
    func recentTransactions(limit: Int) async throws -> [Transaction] { try await base.recentTransactions(limit: limit) }
    func transaction(id: UUID) async throws -> Transaction? { try await base.transaction(id: id) }
    func upsert(_ transactions: [Transaction]) async throws { try await base.upsert(transactions) }
    func deleteTransactions(ids: Set<UUID>) async throws { try await base.deleteTransactions(ids: ids) }
    func count() async throws -> Int { try await base.count() }
    func deleteAll() async throws { try await base.deleteAll() }
    func reviewCandidateTransactions() async throws -> [Transaction] { try await base.reviewCandidateTransactions() }
    func lightTransactionSlices() -> AsyncThrowingStream<[Transaction], Error> { base.lightTransactionSlices() }
    func transactions(ids: Set<UUID>) async throws -> [Transaction] { try await base.transactions(ids: ids) }
    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule], assignableCategoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> Set<UUID> {
        try await base.assignCategoriesToUncategorized(matching: rules, assignableCategoryIDs: assignableCategoryIDs)
    }
    func accountMovementRows() async throws -> [AccountMovementRow] { try await base.accountMovementRows() }
    func purgeOrphanedDependents() async throws -> Int { try await base.purgeOrphanedDependents() }
    func reconciliationCandidates(
        accountID: UUID, window: DateInterval?, externalIDs: Set<String>, statuses: Set<TransactionStatus>
    ) async throws -> [Transaction] {
        try await base.reconciliationCandidates(accountID: accountID, window: window, externalIDs: externalIDs, statuses: statuses)
    }
    func transactions(
        accountID: UUID, source: TransactionSource, uncategorizedOrIn categoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> [Transaction] {
        try await base.transactions(accountID: accountID, source: source, uncategorizedOrIn: categoryIDs)
    }
    func userAnnotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] {
        try await base.userAnnotations(transactionIDs: transactionIDs)
    }
}
