import Foundation
import SwiftData
import Testing

@testable import FinanceTracker

@MainActor
@Suite("MerchantDetailModel")
struct MerchantDetailModelTests {
    /// Kein Netzwerk im Test: Der Provider fällt deterministisch auf die
    /// statischen Referenzkurse zurück (100 USD × 0.92 = 92 EUR).
    struct FailingTransport: HTTPTransport, Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }

    @Test("Händlerdetail übernimmt Analyse-Scope, effektive Semantik und Basiswährung")
    func inheritsAnalyticsScopeAndSemantics() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            fxRateProvider: ECBFXRateProvider(transport: FailingTransport(), cacheURL: nil)
        )

        let selectedAccount = Account(name: "Giro", type: .checking, currency: .eur, source: .demo)
        let otherAccount = Account(name: "Karte", type: .creditCard, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([selectedAccount, otherAccount])

        let parent = Category(name: "Alltag", systemIconName: "basket", colorToken: .orange)
        let child = Category(name: "Einkauf", systemIconName: "cart", colorToken: .green, parentID: parent.id)
        let otherCategory = Category(name: "Reisen", systemIconName: "airplane", colorToken: .teal)
        try await dependencies.categoryRepository.upsert([parent, child, otherCategory])

        func expense(
            _ amount: Decimal,
            currency: CurrencyCode = .eur,
            accountID: UUID? = nil,
            source: TransactionSource = .demo,
            categoryID: UUID? = nil,
            date: Date = Date(),
            merchant: String = "Markt"
        ) -> Transaction {
            Transaction(
                accountID: accountID ?? selectedAccount.id,
                source: source,
                externalID: UUID().uuidString,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -amount, currency: currency),
                bookedAt: date,
                rawMerchantName: merchant,
                merchantDisplayName: merchant,
                categoryID: categoryID ?? child.id
            )
        }

        let included = expense(40)
        let foreign = expense(100, currency: .usd)
        let excludedByUser = expense(80)
        let effectiveTransfer = expense(70)
        let outsideDate = try #require(Calendar.current.date(byAdding: .month, value: -4, to: Date()))
        try await dependencies.transactionRepository.upsert([
            included,
            foreign,
            excludedByUser,
            effectiveTransfer,
            expense(11, accountID: otherAccount.id),
            expense(12, categoryID: otherCategory.id),
            expense(13, source: .manual),
            expense(14, date: outsideDate),
            expense(15, merchant: "Anderer Markt")
        ])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: excludedByUser.id, excludedFromAnalytics: true),
            TransactionAnnotation(transactionID: effectiveTransfer.id, manualKindOverride: .transfer)
        ])

        let analytics = AnalyticsModel(dependencies: dependencies)
        analytics.range = .last3Months
        analytics.filterAccountIDs = [selectedAccount.id]
        analytics.filterCategoryIDs = [parent.id]
        analytics.filterSource = .demo
        await analytics.load()

        let merchant = try #require(analytics.topMerchants.first { $0.name == "Markt" })
        let scope = try #require(analytics.scope)
        // 40 EUR + 100 USD × 0.92 (Referenzkurs) = 132 EUR
        #expect(merchant.amount == 132)
        #expect(scope.query.accountIDs == [selectedAccount.id])
        #expect(scope.query.categoryIDs == [parent.id, child.id])
        #expect(scope.query.sources == [.demo])
        #expect(scope.query.dateInterval != nil)
        #expect(analytics.displayedMonthlyPoints.count == 1)

        let detail = MerchantDetailModel(
            merchantName: merchant.name,
            scope: scope,
            dependencies: dependencies
        )
        await detail.load()

        #expect(detail.total == merchant.amount)
        #expect(detail.transactionCount == 2)
        #expect(Set(detail.transactions.map(\.id)) == [included.id, foreign.id])
        #expect(detail.convertedCurrencies == [.usd])
        #expect(detail.excludedCurrencies.isEmpty)
        #expect(detail.currency == .eur)
    }

    @Test("Schreibweisen eines Händlers sind ein Posten, Liste und Detail zeigen dieselbe Summe")
    func spellingsAreOneMerchant() async throws {
        let dependencies = AppDependencies.make(
            container: try SwiftDataStore(inMemory: true).container,
            baseCurrency: .eur,
            fxRateProvider: ECBFXRateProvider(transport: FailingTransport(), cacheURL: nil)
        )
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        func row(_ amount: Decimal, _ merchant: String?) -> Transaction {
            Transaction(
                accountID: account.id, source: .demo, externalID: UUID().uuidString, status: .booked, kind: .purchase,
                amount: Money(amount: amount, currency: .eur), bookedAt: Date(),
                rawMerchantName: merchant, merchantDisplayName: merchant, categoryID: Category.shopping.id
            )
        }
        try await dependencies.transactionRepository.upsert([
            row(-60, "REWE"), row(-40, "REWE"), row(-20, "Rewe"),
            row(-10, "H & M"), row(-5, "H & M"), row(-3, "H&M"),
            row(-2, nil)
        ])

        let analytics = AnalyticsModel(dependencies: dependencies)
        await analytics.load()
        #expect(analytics.topMerchants.map(\.name) == ["REWE", "H & M", String(localized: "Unbekannt")])
        #expect(analytics.topMerchants.map(\.amount) == [120, 18, 2])

        let scope = try #require(analytics.scope)
        for merchant in analytics.topMerchants {
            let detail = MerchantDetailModel(merchantName: merchant.name, scope: scope, dependencies: dependencies)
            await detail.load()
            #expect(detail.total == merchant.amount)
        }
    }

    @Test("Durchschnitt zählt nur Käufe, Erstattungen mindern nur die Summe")
    func averageIgnoresRefundsInCount() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            fxRateProvider: ECBFXRateProvider(transport: FailingTransport(), cacheURL: nil)
        )
        let account = Account(name: "Karte", type: .creditCard, currency: .eur, source: .demo)
        try await dependencies.accountRepository.upsert([account])
        func row(_ amount: Decimal, kind: TransactionKind) -> Transaction {
            Transaction(
                accountID: account.id,
                source: .demo,
                externalID: UUID().uuidString,
                status: .booked,
                kind: kind,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: Date(),
                rawMerchantName: "Versand",
                merchantDisplayName: "Versand",
                categoryID: Category.shopping.id
            )
        }
        try await dependencies.transactionRepository.upsert([
            row(-50, kind: .purchase),
            row(-30, kind: .purchase),
            row(20, kind: .refund)
        ])

        let analytics = AnalyticsModel(dependencies: dependencies)
        await analytics.load()
        let scope = try #require(analytics.scope)
        let detail = MerchantDetailModel(merchantName: "Versand", scope: scope, dependencies: dependencies)
        await detail.load()

        #expect(detail.total == 60)
        #expect(detail.transactionCount == 3)
        #expect(detail.purchaseCount == 2)
        #expect(detail.average == 30)
    }
}
