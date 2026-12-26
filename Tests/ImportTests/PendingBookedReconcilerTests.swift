import Foundation
import Testing

@testable import FinanceTracker

@Suite("PendingBookedReconciler")
struct PendingBookedReconcilerTests {
    private let reconciler = PendingBookedReconciler()
    private let accountID = UUID()

    private func pending(date: Date, amount: Decimal = -18.3, merchant: String = "MCDONALDS 155") -> Transaction {
        Transaction(
            accountID: accountID,
            source: .genericCSV,
            status: .pending,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            authorizedAt: date,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    private func booked(date: Date, amount: Decimal = -18.3, merchant: String = "MCDONALDS 155") -> Transaction {
        Transaction(
            accountID: accountID,
            source: .genericCSV,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: date,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Booked-Varianten matchen Pending-Kandidaten")
    func matchesCandidates() {
        let candidate = pending(date: date("2026-08-23 09:10:38"))

        #expect(reconciler.findTarget(for: booked(date: date("2026-08-24 10:00:00")), among: [candidate]) != nil)
        #expect(reconciler.findTarget(for: booked(date: date("2026-08-20 03:00:00")), among: [candidate]) != nil)
    }

    @Test("Von der Bank abgeschnittene Namen gehören zusammen, ein kurzes Einzelwort nicht")
    func truncatedNames() {
        #expect(CategoryRuleEngine.isSameMerchant("STADTWERKE MUSTERST", "STADTWERKE MUSTERSTADT GMBH"))
        #expect(!CategoryRuleEngine.isSameMerchant("REWE", "REWERT AUTOHAUS"))
    }

    @Test("Zu große Abweichungen werden nicht gematcht")
    func rejectsNonMatches() {
        let candidate = pending(date: date("2026-08-23 09:10:38"))

        #expect(reconciler.findTarget(for: booked(date: date("2026-09-05 09:00:00")), among: [candidate]) == nil)
        #expect(reconciler.findTarget(for: booked(date: date("2026-08-24 09:00:00"), amount: -42), among: [candidate]) == nil)
        #expect(reconciler.findTarget(for: booked(date: date("2026-08-24 09:00:00"), merchant: "TOTALLY DIFFERENT SHOP"), among: [candidate]) == nil)

        var otherAccount = booked(date: date("2026-08-24 09:00:00"))
        otherAccount.accountID = UUID()
        #expect(reconciler.findTarget(for: otherAccount, among: [candidate]) == nil)
    }

    @Test("Ein Händlername im Inneren eines anderen Worts ist nicht derselbe Händler")
    func merchantsMatchWholeWords() {
        let rewe = pending(date: date("2026-08-23 09:10:38"), merchant: "REWE")
        let day = date("2026-08-24 10:00:00")

        #expect(reconciler.findTarget(for: booked(date: day, merchant: "BREWERY MUSTER"), among: [rewe]) == nil)
        #expect(reconciler.findTarget(for: booked(date: day, merchant: "REWE MARKT 12"), among: [rewe]) != nil)

        var wallet = rewe
        wallet.source = .manual
        wallet.sourceFingerprint = WalletPaymentOrigin.fingerprintPrefix + wallet.id.uuidString
        let matcher = WalletPaymentMatcher()
        #expect(matcher.matchWalletPending(for: booked(date: day, merchant: "BREWERY MUSTER"), among: [wallet]) == nil)
        #expect(matcher.matchWalletPending(for: booked(date: day, merchant: "REWE MARKT 12"), among: [wallet]) != nil)
    }

    private func makeCategoryPipeline() async throws -> (AppDependencies, ImportPipeline) {
        let dependencies = try AppDependencies.inMemory()
        try await dependencies.categoryRepository.upsert(Category.defaultCatalog())
        let pipeline = ImportPipeline(
            providers: [GenericCSVProvider(fallbackCurrency: .eur)],
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository
        )
        return (dependencies, pipeline)
    }

    @Test("Pending→Booked übernimmt erst dann passende Kategorie, wenn noch keine gesetzt ist")
    func reconciliationAdoptsNewRuleCategory() async throws {
        let (dependencies, pipeline) = try await makeCategoryPipeline()

        _ = try await pipeline.run(ImportFile(fileName: nil, data: pendingCSV()), into: accountID)
        try await dependencies.ruleRepository.upsert([
            CategoryRule(priority: 1, condition: .merchantEquals("McDonald's"), categoryID: Category.restaurants.id)
        ])

        _ = try await pipeline.run(ImportFile(fileName: nil, data: bookedCSV()), into: accountID)

        let stored = try #require(await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        #expect(stored.status == .booked)
        #expect(stored.categoryID == Category.restaurants.id)
    }

    @Test("Pending→Booked bewahrt eine vorhandene Nutzerkategorie")
    func reconciliationPreservesExistingCategory() async throws {
        let (dependencies, pipeline) = try await makeCategoryPipeline()

        _ = try await pipeline.run(ImportFile(fileName: nil, data: pendingCSV()), into: accountID)
        var pending = try #require(await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        pending.categoryID = Category.groceries.id
        try await dependencies.transactionRepository.upsert([pending])
        try await dependencies.ruleRepository.upsert([
            CategoryRule(priority: 1, condition: .merchantEquals("McDonald's"), categoryID: Category.restaurants.id)
        ])

        _ = try await pipeline.run(ImportFile(fileName: nil, data: bookedCSV()), into: accountID)

        let stored = try #require(await dependencies.transactionRepository.transactions(matching: TransactionQuery()).first)
        #expect(stored.categoryID == Category.groceries.id)
    }
}

private func date(_ string: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string.replacingOccurrences(of: " ", with: "T") + "Z")!
}

private extension PendingBookedReconcilerTests {
    func pendingCSV() -> Data {
        Data("""
        timestamp,type,description,status,amount,currency
        2026-08-23 09:10:38 UTC,card_spend,MCDONALDS 155,PENDING,18.3,EUR
        """.utf8)
    }

    func bookedCSV() -> Data {
        Data("""
        timestamp,type,description,status,amount,currency
        2026-08-24 12:00:00 UTC,card_spend,MCDONALDS 155,CLEARED,18.3,EUR
        """.utf8)
    }
}
