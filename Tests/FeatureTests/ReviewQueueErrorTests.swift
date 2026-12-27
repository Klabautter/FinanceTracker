import Foundation
import Testing

@testable import FinanceTracker

struct FailingTransactionRepository: ForwardingTransactionRepository {
    enum Failure: Error { case injected }

    let base: TransactionRepository

    func upsert(_ transactions: [Transaction]) async throws {
        throw Failure.injected
    }

    func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws {
        throw Failure.injected
    }

    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule],
        assignableCategoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> CategoryAssignmentResult {
        throw Failure.injected
    }
}

@MainActor
@Suite("ReviewQueueErrorHandling")
struct ReviewQueueErrorHandlingTests {
    private struct FailingRuleRepository: CategoryRuleRepository {
        struct Failure: Error {}
        func rules() async throws -> [CategoryRule] { [] }
        func upsert(_ rules: [CategoryRule]) async throws { throw Failure() }
        func delete(id: UUID) async throws {}
    }

    private func makeDependencies(failUpsert: Bool, failRules: Bool = false) throws -> AppDependencies {
        let dependencies = try AppDependencies.inMemory()
        return dependencies.replacing(
            transactions: failUpsert ? FailingTransactionRepository(base: dependencies.transactionRepository) : nil,
            rules: failRules ? FailingRuleRepository() : nil
        )
    }

    private func uncategorizedItem() -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .openBanking,
            status: .booked,
            amount: Money(amount: -10, currency: .eur),
            bookedAt: Date(),
            rawMerchantName: "Kiosk"
        )
    }

    @Test("assignCategory Fehler: Item bleibt, Fehlermeldung gesetzt")
    func assignFailureKeepsItemAndSetsError() async throws {
        var dependencies = try AppDependencies.inMemory()
        let txn = uncategorizedItem()
        try await dependencies.transactionRepository.upsert([txn])

        // Jetzt Repo gegen Failing austauschen, Container bleibt gleich.
        let failingRepo = FailingTransactionRepository(base: dependencies.transactionRepository)
        dependencies = dependencies.replacing(transactions: failingRepo)

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()

        let item = try #require(model.items.first { $0.transaction.id == txn.id })
        await model.assignCategory(item.transaction, categoryID: UUID())

        #expect(model.actionError != nil)
        #expect(model.items.contains { $0.id == item.id })
    }

    @Test("Fehlgeschlagene Sammelzuordnung lässt die Vorschläge offen und erzeugt kein Undo")
    func bulkAssignmentFailureKeepsSuggestions() async throws {
        let dependencies = try makeDependencies(failUpsert: true)
        let repository = try #require(dependencies.transactionRepository as? FailingTransactionRepository)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let food = Category(name: "Lebensmittel", systemIconName: "cart")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([food])
        let transactions = (1...5).map { number in
            Transaction(
                accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                amount: Money(amount: -12, currency: .eur), bookedAt: Date(),
                rawMerchantName: "Testmarkt", merchantDisplayName: "Testmarkt",
                categoryID: number <= 3 ? food.id : nil
            )
        }
        try await repository.base.upsert(transactions)
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let layout = ReviewQueueLayout(model: model)
        try #require(layout.bulkCount == 2)
        #expect(layout.sections[.suggestions]?.count == 2)
        await model.acceptAllSuggestions()
        #expect(model.actionError != nil)
        #expect(!model.isAcceptingAllSuggestions)
        #expect(model.processingTransactionIDs.isEmpty)
        #expect(!model.canUndoReview)
        #expect(model.bulkAcceptableEntries.count == 2)
        #expect(try await dependencies.ruleRepository.rules().isEmpty)
    }

    @Test("Regel nicht gespeichert: Die Zuordnung gilt trotzdem und der Fehler bleibt sichtbar")
    func ruleFailureKeepsSavedCategory() async throws {
        let dependencies = try makeDependencies(failUpsert: false, failRules: true)
        // USD auf einem Euro-Konto: Der zweite Prüfgrund bleibt offen.
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let category = Category(name: "Einkauf", systemIconName: "cart")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([category])
        var transaction = uncategorizedItem()
        transaction.accountID = account.id
        transaction.amount = Money(amount: -10, currency: .usd)
        try await dependencies.transactionRepository.upsert([transaction])
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entry = try #require(model.entries.first)
        #expect(entry.reasons == [.uncategorized, .foreignCurrency])

        await model.assignCategory(entry.transaction, categoryID: category.id, scope: .merchant)

        #expect(try await dependencies.transactionRepository.transaction(id: transaction.id)?.categoryID == category.id)
        let remaining = try #require(model.entries.first)
        #expect(remaining.reasons == [.foreignCurrency])
        #expect(remaining.transaction.categoryID == category.id)
        #expect(model.actionError == "Die Regel konnte nicht gespeichert werden.")
        #expect(model.loadedRevision == model.dataRevision)

        await model.undoReview()
        #expect(try await dependencies.transactionRepository.transaction(id: transaction.id)?.categoryID == nil)
    }

    @Test("Load-Fehler zeigt Fehler statt 'Alles geprüft'")
    func loadFailureShowsError() async throws {
        let dependencies = try AppDependencies.inMemory().replacing(transactions: BrokenReadRepository())

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()

        #expect(model.loadState.failureMessage != nil)
    }

    @Test("Geprüft persistiert Annotation und entfernt alle Gründe der Transaktion")
    func reviewedRemovesEveryItemForTransaction() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        var transaction = uncategorizedItem()
        transaction.accountID = account.id
        transaction.amount = Money(amount: -10, currency: .usd)
        try await dependencies.transactionRepository.upsert([transaction])

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let item = try #require(model.items.first { $0.transaction.id == transaction.id })
        #expect(model.items.filter { $0.transaction.id == transaction.id }.count == 2)

        await model.markReviewed(item.transaction)

        #expect(model.items.allSatisfy { $0.transaction.id != transaction.id })
        let annotation = try #require(
            await dependencies.transactionAnnotationRepository.annotation(transactionID: transaction.id)
        )
        #expect(annotation.reviewed)
    }

    @Test("Für Händler merken aktualisiert die Regel und zieht nur unkategorisierte Treffer nach")
    func rememberMerchantUpdatesRuleAndBackfillsUncategorized() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        try await dependencies.categoryRepository.upsert(Category.defaultCatalog())
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let merchantID = UUID()

        func transaction(categoryID: UUID? = nil) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .openBanking,
                status: .booked,
                amount: Money(amount: -10, currency: .eur),
                bookedAt: Date(),
                rawMerchantName: "SPAR MARKT",
                merchantID: merchantID,
                merchantDisplayName: "SPAR",
                categoryID: categoryID
            )
        }

        let selected = transaction()
        let matchingUncategorized = transaction()
        let consciouslyCategorized = transaction(categoryID: Category.restaurants.id)
        try await dependencies.transactionRepository.upsert([
            selected, matchingUncategorized, consciouslyCategorized
        ])
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let item = try #require(model.items.first {
            $0.transaction.id == selected.id && $0.reason == .uncategorized
        })
        let revisionBefore = dependencies.changeTracker.revision

        await model.assignCategory(item.transaction, categoryID: Category.groceries.id, scope: .merchant)

        #expect(try await dependencies.transactionRepository.transaction(id: selected.id)?.categoryID == Category.groceries.id)
        #expect(try await dependencies.transactionRepository.transaction(id: matchingUncategorized.id)?.categoryID == Category.groceries.id)
        #expect(try await dependencies.transactionRepository.transaction(id: consciouslyCategorized.id)?.categoryID == Category.restaurants.id)
        #expect(model.items.allSatisfy {
            $0.reason != .uncategorized
                || ($0.transaction.id != selected.id && $0.transaction.id != matchingUncategorized.id)
        })
        let initialRule = try #require(await dependencies.ruleRepository.rules().first)
        #expect(initialRule.condition == .merchantIDEquals(merchantID))
        #expect(dependencies.changeTracker.revision == revisionBefore + 1)

        let corrected = transaction()
        try await dependencies.transactionRepository.upsert([corrected])
        await model.assignCategory(
            corrected,
            categoryID: Category.restaurants.id,
            scope: .merchant
        )

        let rules = try await dependencies.ruleRepository.rules()
        #expect(rules.count == 1)
        #expect(rules.first?.id == initialRule.id)
        #expect(rules.first?.categoryID == Category.restaurants.id)
        #expect(try await dependencies.transactionRepository.transaction(id: matchingUncategorized.id)?.categoryID == Category.groceries.id)
    }

    @Test("Review lehnt Aggregationskategorien als direktes Ziel ab")
    func reviewRejectsParentCategory() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        try await dependencies.categoryRepository.upsert(Category.defaultCatalog())
        let transaction = uncategorizedItem()
        try await dependencies.transactionRepository.upsert([transaction])
        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let item = try #require(model.items.first { $0.transaction.id == transaction.id })

        await model.assignCategory(item.transaction, categoryID: Category.food.id)

        #expect(model.actionError != nil)
        #expect(try await dependencies.transactionRepository.transaction(id: transaction.id)?.categoryID == nil)
        #expect(model.items.contains { $0.id == item.id })
    }

    @Test("Transfer-Markierung behält beide Buchungen und schließt deren Review ab")
    func transferActionIsNonDestructive() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let debit = Transaction(
            accountID: account.id,
            source: .manual,
            amount: Money(amount: -50, currency: .eur),
            bookedAt: Date(),
            rawMerchantName: "Eigenübertrag"
        )
        let credit = Transaction(
            accountID: account.id,
            source: .manual,
            amount: Money(amount: 50, currency: .eur),
            bookedAt: Date(),
            rawMerchantName: "Eigenübertrag"
        )
        try await dependencies.transactionRepository.upsert([debit, credit])
        let model = ReviewQueueModel(dependencies: dependencies)

        await model.markAsTransfer(debit, linkedTransactionID: credit.id)

        #expect(try await dependencies.transactionRepository.count() == 2)
        let annotations = try await dependencies.transactionAnnotationRepository.annotations(
            transactionIDs: [debit.id, credit.id]
        )
        #expect(annotations.count == 2)
        #expect(annotations.allSatisfy { $0.manualKindOverride == .transfer && $0.reviewed })
        #expect(model.actionError == nil)
    }

    private struct SaveFailingRepository: ForwardingTransactionRepository {
        let base: any TransactionRepository
        func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws {
            throw FailingTransactionRepository.Failure.injected
        }
    }

    @Test("Umbuchung bestätigen: Scheitert das Speichern, bleiben die Transaktionen wirklich unverändert")
    func failedTransferLeavesTransactionsUnchanged() async throws {
        let base = try makeDependencies(failUpsert: false)
        try await base.categoryRepository.upsert(Category.defaultCatalog())
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await base.accountRepository.upsert([account])
        let pair = [Decimal(-50), 50].map { amount in
            Transaction(
                accountID: account.id, source: .manual, amount: Money(amount: amount, currency: .eur),
                bookedAt: Date(), rawMerchantName: "Eigenübertrag", categoryID: Category.groceries.id
            )
        }
        try await base.transactionRepository.upsert(pair)
        let ids = Set(pair.map(\.id))
        let dependencies = base.replacing(transactions: SaveFailingRepository(base: base.transactionRepository))
        let model = ReviewQueueModel(dependencies: dependencies)

        await model.markAsTransfer(pair[0], linkedTransactionID: pair[1].id)

        #expect(model.actionError != nil)
        #expect(!dependencies.undoService.canUndo)
        #expect(try await base.transactionRepository.transactions(ids: ids).allSatisfy { $0.categoryID == Category.groceries.id })
        #expect(try await base.transactionAnnotationRepository.annotations(transactionIDs: ids).isEmpty)

        // Gelingt es, ist alles ein Schritt.
        let working = ReviewQueueModel(dependencies: base)
        await working.markAsTransfer(pair[0], linkedTransactionID: pair[1].id)
        #expect(try await base.transactionRepository.transactions(ids: ids).allSatisfy { $0.categoryID == Category.transfers.id })
        await base.undoService.undo()
        #expect(try await base.transactionRepository.transactions(ids: ids).allSatisfy { $0.categoryID == Category.groceries.id })
        #expect(try await base.transactionAnnotationRepository.annotations(transactionIDs: ids).isEmpty)
    }

    @Test("Workspace bündelt mehrere Hinweise pro Transaktion")
    func workspaceBundlesReasonsByTransaction() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        // USD-Buchung auf einem Euro-Konto: passt nicht zum Konto, also Prüffall.
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        var transaction = uncategorizedItem()
        transaction.accountID = account.id
        transaction.amount = Money(amount: -12, currency: .usd)
        try await dependencies.transactionRepository.upsert([transaction])

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()

        let entry = try #require(model.entries.first { $0.id == transaction.id })
        #expect(model.items.filter { $0.transaction.id == transaction.id }.count == 2)
        #expect(model.entries.filter { $0.id == transaction.id }.count == 1)
        #expect(entry.reasons == [.uncategorized, .foreignCurrency])
        #expect(entry.primaryAction == .categorize)
        let layout = ReviewQueueLayout(model: model)
        let row = try #require(layout.rows.first { $0.id == transaction.id })
        #expect(layout.rows.count == 1)
        #expect(row.section == .categorize)
        #expect(row.otherReasons == [.foreignCurrency])
    }

    @Test("Ähnliche Händler entsprechen exakt der später gespeicherten Regel")
    func similarMerchantCountUsesLearnedRuleSemantics() async throws {
        let dependencies = try makeDependencies(failUpsert: false)
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])

        func transaction(merchant: String) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .openBanking,
                amount: Money(amount: -8, currency: .eur),
                bookedAt: Date(),
                rawMerchantName: merchant
            )
        }

        let first = transaction(merchant: "SPAR 1234")
        let second = transaction(merchant: "SPAR 9876")
        let unrelated = transaction(merchant: "SPARROW STORE")
        try await dependencies.transactionRepository.upsert([first, second, unrelated])

        let model = ReviewQueueModel(dependencies: dependencies)
        await model.load()
        let entry = try #require(model.entries.first { $0.id == first.id })

        #expect(model.similarUncategorizedCount(for: entry) == 2)
    }
}

struct BrokenReadRepository: TransactionRepository {
    struct ReadFailed: Error {}

    func transactions(matching query: TransactionQuery) async throws -> [Transaction] {
        throw ReadFailed()
    }

    func transactions(accountID: UUID, source: TransactionSource) async throws -> [Transaction] { [] }
    func recentTransactions(limit: Int) async throws -> [Transaction] { [] }
    func transactionPage(matching q: TransactionQuery, sort: TransactionSortOrder, offset: Int, limit: Int) async throws -> TransactionPage {
        .init(transactions: [], hasMore: false)
    }
    func transaction(id: UUID) async throws -> Transaction? { nil }
    func upsert(_ t: [Transaction]) async throws {}
    func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws {}
    func mergeTransactions(into kept: [Transaction], removing: [Transaction.ID: Transaction.ID]) async throws {}
    func deleteTransactions(ids: Set<UUID>) async throws {}
    func bundle(ids: Set<UUID>) async throws -> TransactionBundle { throw ReadFailed() }
    func restore(_ bundle: TransactionBundle) async throws -> Set<Transaction.ID> { [] }
    func count() async throws -> Int { 0 }
    func reviewCandidateTransactions() async throws -> [Transaction] { throw ReadFailed() }
    func lightTransactionSlices() -> AsyncThrowingStream<[Transaction], Error> {
        AsyncThrowingStream { $0.finish(throwing: ReadFailed()) }
    }
    func transactions(ids: Set<UUID>) async throws -> [Transaction] { throw ReadFailed() }
    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule],
        assignableCategoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> CategoryAssignmentResult {
        throw ReadFailed()
    }
    func accountMovementRows() async throws -> [AccountMovementRow] { throw ReadFailed() }
    func purgeOrphanedDependents() async throws -> Int { 0 }
    func reconciliationCandidates(
        accountID: UUID,
        window: DateInterval?,
        externalIDs: Set<String>,
        statuses: Set<TransactionStatus>
    ) async throws -> [Transaction] {
        throw ReadFailed()
    }
    func transactions(
        accountID: UUID,
        source: TransactionSource,
        uncategorizedOrIn categoryIDs: Set<FinanceTracker.Category.ID>
    ) async throws -> [Transaction] { [] }
    func userAnnotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation] { [] }
}
