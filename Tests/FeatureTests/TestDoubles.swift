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
    func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws {
        try await base.save(transactions, annotations: annotations)
    }
    func mergeTransactions(into kept: [Transaction], removing: [Transaction.ID: Transaction.ID]) async throws {
        try await base.mergeTransactions(into: kept, removing: removing)
    }
    func deleteTransactions(ids: Set<UUID>) async throws { try await base.deleteTransactions(ids: ids) }
    func bundle(ids: Set<UUID>) async throws -> TransactionBundle { try await base.bundle(ids: ids) }
    func restore(_ bundle: TransactionBundle) async throws -> Set<Transaction.ID> { try await base.restore(bundle) }
    func count() async throws -> Int { try await base.count() }
    func reviewCandidateTransactions() async throws -> [Transaction] { try await base.reviewCandidateTransactions() }
    func lightTransactionSlices() -> AsyncThrowingStream<[Transaction], Error> { base.lightTransactionSlices() }
    func transactions(ids: Set<UUID>) async throws -> [Transaction] { try await base.transactions(ids: ids) }
    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule], assignableCategoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> CategoryAssignmentResult {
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

/// Reicht alles an `base` weiter; Lesezugriffe scheitern, solange `failsReads` gilt.
final class SwitchableAccountRepository: AccountRepository, @unchecked Sendable {
    struct ReadFailed: Error {}

    let base: any AccountRepository
    private let lock = NSLock()
    private var fails: Bool

    init(base: any AccountRepository, failsReads: Bool) {
        self.base = base
        fails = failsReads
    }

    var failsReads: Bool {
        get { lock.withLock { fails } }
        set { lock.withLock { fails = newValue } }
    }

    private func checkRead() throws {
        if failsReads { throw ReadFailed() }
    }

    func accounts() async throws -> [Account] {
        try checkRead()
        return try await base.accounts()
    }
    func account(id: UUID) async throws -> Account? {
        try checkRead()
        return try await base.account(id: id)
    }
    func account(providerAccountID: String, connectionID: UUID) async throws -> Account? {
        try checkRead()
        return try await base.account(providerAccountID: providerAccountID, connectionID: connectionID)
    }
    func upsert(_ accounts: [Account]) async throws { try await base.upsert(accounts) }
    func deleteAccountWithTransactions(id: UUID) async throws { try await base.deleteAccountWithTransactions(id: id) }
    func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws {
        try await base.saveReportedBalance(balance, accountID: accountID)
    }
}

/// Reicht an `base` weiter; genannte Zugriffe scheitern, bis der Test sie
/// wieder freigibt.
actor FailableRecurringCommitmentRepository: RecurringCommitmentRepository {
    enum Access: Sendable { case upsert, addOccurrence, occurrences, allOccurrences }
    struct Unavailable: Error {}

    private let base: any RecurringCommitmentRepository
    private var failing: Set<Access>

    init(base: any RecurringCommitmentRepository, failing: Set<Access> = []) {
        self.base = base
        self.failing = failing
    }

    func setFailing(_ failing: Set<Access>) { self.failing = failing }

    private func check(_ access: Access) throws {
        if failing.contains(access) { throw Unavailable() }
    }

    func commitments() async throws -> [RecurringCommitment] { try await base.commitments() }
    func upsert(_ commitments: [RecurringCommitment]) async throws {
        try check(.upsert)
        try await base.upsert(commitments)
    }
    func delete(id: UUID) async throws { try await base.delete(id: id) }
    func occurrences(commitmentID: UUID) async throws -> [RecurringOccurrence] {
        try check(.occurrences)
        return try await base.occurrences(commitmentID: commitmentID)
    }
    func allOccurrences() async throws -> [RecurringOccurrence] {
        try check(.allOccurrences)
        return try await base.allOccurrences()
    }
    func addOccurrence(_ occurrence: RecurringOccurrence) async throws {
        try check(.addOccurrence)
        try await base.addOccurrence(occurrence)
    }
    func removeOccurrence(id: UUID) async throws { try await base.removeOccurrence(id: id) }
}

/// Reicht an `base` weiter; genannte Zugriffe scheitern, bis der Test sie
/// wieder freigibt.
actor FailableConnectionRepository: ConnectionRepository {
    enum Access: Sendable { case readOne, disconnect }
    struct Unavailable: Error {}

    private let base: any ConnectionRepository
    private var failing: Set<Access>

    init(base: any ConnectionRepository, failing: Set<Access>) {
        self.base = base
        self.failing = failing
    }

    func setFailing(_ failing: Set<Access>) { self.failing = failing }

    func connections() async throws -> [Connection] { try await base.connections() }
    func connection(id: UUID) async throws -> Connection? {
        if failing.contains(.readOne) { throw Unavailable() }
        return try await base.connection(id: id)
    }
    func upsert(_ connections: [Connection]) async throws { try await base.upsert(connections) }
    func delete(id: UUID) async throws { try await base.delete(id: id) }
    func disconnect(id: UUID) async throws {
        if failing.contains(.disconnect) { throw Unavailable() }
        try await base.disconnect(id: id)
    }
}
