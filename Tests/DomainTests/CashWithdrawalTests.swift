import Foundation
import Testing

@testable import FinanceTracker

/// Das gemeinsame Speichern scheitert, Einzelzugriffe gelingen.
private struct FailingSaveTransactionRepository: ForwardingTransactionRepository {
    struct SaveFailed: Error {}
    let base: any TransactionRepository
    func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws { throw SaveFailed() }
}

@Suite("Bargeldabhebung → Geldbeutel")
struct CashWithdrawalTests {
    private func txn(_ amount: String, account: UUID, description: String?, merchant: String? = nil, currency: CurrencyCode = .eur, status: TransactionStatus = .booked) -> Transaction {
        Transaction(
            accountID: account,
            source: .openBanking,
            externalID: UUID().uuidString,
            status: status,
            amount: Money(amount: Decimal(string: amount)!, currency: currency),
            bookedAt: Date(timeIntervalSince1970: 1_790_000_000),
            rawDescription: description,
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Erkennung: Geldautomat, Bargeldauszahlung, ATM als Wort; Cashback und Einnahmen nicht")
    func detector() {
        let giro = UUID()
        #expect(CashWithdrawalDetector.isWithdrawal(txn("-100", account: giro, description: "GELDAUTOMAT 1234 WIEN")))
        #expect(CashWithdrawalDetector.isWithdrawal(txn("-50", account: giro, description: "Bargeldauszahlung Sparkasse")))
        #expect(CashWithdrawalDetector.isWithdrawal(txn("-20", account: giro, description: nil, merchant: "ATM Bankomat")))
        #expect(CashWithdrawalDetector.isWithdrawal(txn("-20", account: giro, description: "CASH WITHDRAWAL LONDON")))
        #expect(!CashWithdrawalDetector.isWithdrawal(txn("-20", account: giro, description: "ATMOSPHERE BAR")))
        #expect(!CashWithdrawalDetector.isWithdrawal(txn("-20", account: giro, description: "REWE CASHBACK 5 EUR")))
        #expect(!CashWithdrawalDetector.isWithdrawal(txn("100", account: giro, description: "GELDAUTOMAT EINZAHLUNG")))
        #expect(!CashWithdrawalDetector.isWithdrawal(txn("-100", account: giro, description: "GELDAUTOMAT", status: .cancelled)))
        #expect(!CashWithdrawalDetector.isWithdrawal(txn("-30", account: giro, description: "BILLA DANKT")))
    }

    @Test("Gegenbuchung im Bargeldkonto, Quelle wird Transfer, zweiter Aufruf legt nichts doppelt an")
    func mirrorCreatesCounterpartOnce() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: InMemoryAppPreferences())
        let giro = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual, openingBalance: 20)
        try await dependencies.accountRepository.upsert([giro, cash])
        let withdrawal = txn("-100", account: giro.id, description: "GELDAUTOMAT 4711")
        try await dependencies.transactionRepository.upsert([withdrawal])

        let useCase = MirrorCashWithdrawal(dependencies: dependencies)
        let outcome = try await useCase.mirror(withdrawal, into: cash, sourceAccountName: giro.name)
        guard case .created(let counterpart) = outcome else {
            Issue.record("Erwartet .created, war \(outcome)"); return
        }
        #expect(counterpart.accountID == cash.id)
        #expect(counterpart.amount == Money(amount: 100, currency: .eur))
        #expect(counterpart.kind == .transfer)
        #expect(counterpart.source == .manual)
        #expect(counterpart.categoryID == Category.transfers.id)
        #expect(counterpart.merchantDisplayName == "Bargeldabhebung")
        #expect(counterpart.rawDescription?.contains("Giro") == true)

        let annotation = try #require(try await dependencies.transactionAnnotationRepository.annotation(transactionID: withdrawal.id))
        #expect(annotation.manualKindOverride == .transfer)

        #expect(try await useCase.mirror(withdrawal, into: cash, sourceAccountName: giro.name) == .alreadyMirrored)
        var query = TransactionQuery()
        query.accountIDs = [cash.id]
        #expect(try await dependencies.transactionRepository.transactions(matching: query).count == 1)

        // Stand im Bargeldkonto: 20 + 100.
        let model = await MainActor.run { AccountsModel(dependencies: dependencies) }
        await model.load()
        let summary = try #require(await MainActor.run { model.accounts.first { $0.id == cash.id } })
        #expect(summary.balance?.amount == 120)
    }

    @Test("Scheitert das Speichern, bleibt keine halbe Umbuchung; der nächste Versuch legt beides an")
    func failedMirrorLeavesNothingBehind() async throws {
        let dependencies = try AppDependencies.inMemory()
        let giro = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([giro, cash])
        let withdrawal = txn("-100", account: giro.id, description: "GELDAUTOMAT 4711")
        try await dependencies.transactionRepository.upsert([withdrawal])

        let failing = MirrorCashWithdrawal(dependencies: dependencies.replacing(
            transactions: FailingSaveTransactionRepository(base: dependencies.transactionRepository)
        ))
        await #expect(throws: FailingSaveTransactionRepository.SaveFailed.self) {
            _ = try await failing.mirror(withdrawal, into: cash, sourceAccountName: giro.name)
        }
        #expect(try await dependencies.transactionRepository.count() == 1)
        #expect(try await dependencies.transactionAnnotationRepository.annotation(transactionID: withdrawal.id)?.manualKindOverride == nil)

        guard case .created = try await MirrorCashWithdrawal(dependencies: dependencies)
            .mirror(withdrawal, into: cash, sourceAccountName: giro.name) else {
            Issue.record("Erwartet .created"); return
        }
        #expect(try await dependencies.transactionAnnotationRepository.annotation(transactionID: withdrawal.id)?.manualKindOverride == .transfer)
    }

    @Test("Fremdwährung, Einnahmen und Buchungen des Bargeldkontos selbst werden nicht gespiegelt")
    func mirrorRejectsIneligible() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: InMemoryAppPreferences())
        let usdCard = Account(name: "USD-Karte", type: .creditCard, currency: .usd, source: .openBanking)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([usdCard, cash])
        let useCase = MirrorCashWithdrawal(dependencies: dependencies)

        #expect(try await useCase.mirror(txn("-40", account: usdCard.id, description: "ATM", currency: .usd), into: cash, sourceAccountName: "x") == .currencyMismatch)
        #expect(try await useCase.mirror(txn("40", account: usdCard.id, description: "ATM"), into: cash, sourceAccountName: "x") == .notEligible)
        #expect(try await useCase.mirror(txn("-40", account: cash.id, description: "ATM"), into: cash, sourceAccountName: "x") == .notEligible)
    }

    @Test("Automatik: nur mit eingestelltem, aktivem Bargeldkonto; erkennt nur Abhebungen")
    func automationRespectsPreference() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let preferences = InMemoryAppPreferences()
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: preferences)
        let giro = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual, openingBalance: 0)
        try await dependencies.accountRepository.upsert([giro, cash])
        let candidates = [
            txn("-100", account: giro.id, description: "GELDAUTOMAT 1"),
            txn("-60", account: giro.id, description: "BANKOMAT 2"),
            txn("-12", account: giro.id, description: "BILLA")
        ]
        try await dependencies.transactionRepository.upsert(candidates)
        let useCase = MirrorCashWithdrawal(dependencies: dependencies)

        #expect(try await useCase.mirrorDetectedWithdrawals(in: candidates) == 0)

        preferences.setCashWithdrawalTargetAccountID(cash.id)
        #expect(try await useCase.mirrorDetectedWithdrawals(in: candidates) == 2)
        #expect(try await useCase.mirrorDetectedWithdrawals(in: candidates) == 0)

        var query = TransactionQuery()
        query.accountIDs = [cash.id]
        let mirrored = try await dependencies.transactionRepository.transactions(matching: query)
        #expect(mirrored.map(\.amount.amount).sorted() == [60, 100])
    }

    /// Automatik mit Giro- und zwei Bargeldkonten.
    private func automation() async throws -> (dependencies: AppDependencies, preferences: InMemoryAppPreferences, giro: Account, cash: [Account]) {
        let store = try SwiftDataStore(inMemory: true)
        let preferences = InMemoryAppPreferences()
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur, preferences: preferences)
        let giro = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        let cash = ["Geldbeutel", "Spardose"].map { Account(name: $0, type: .cash, currency: .eur, source: .manual) }
        try await dependencies.accountRepository.upsert([giro] + cash)
        preferences.setCashWithdrawalTargetAccountID(cash[0].id)
        return (dependencies, preferences, giro, cash)
    }

    private func credits(_ dependencies: AppDependencies) async throws -> [Decimal] {
        var query = TransactionQuery()
        query.sources = [.manual]
        return try await dependencies.transactionRepository.transactions(matching: query).map(\.amount.amount)
    }

    @Test("Vorgemerkt wird nichts gutgeschrieben; gebucht dann einmal, mit dem endgültigen Betrag")
    func pendingWithdrawalWaits() async throws {
        let (dependencies, _, giro, _) = try await automation()
        let useCase = MirrorCashWithdrawal(dependencies: dependencies)
        let hold = txn("-100", account: giro.id, description: "GELDAUTOMAT 1", status: .pending)
        try await dependencies.transactionRepository.upsert([hold])
        #expect(try await useCase.mirrorDetectedWithdrawals(in: [hold]) == 0)

        var booked = hold
        booked.status = .booked
        booked.amount = Money(amount: Decimal(string: "-102.5")!, currency: .eur)
        try await dependencies.transactionRepository.upsert([booked])
        #expect(try await useCase.mirrorDetectedWithdrawals(in: [booked]) == 1)
        #expect(try await credits(dependencies) == [Decimal(string: "102.5")!])
    }

    @Test("Anderes Zielkonto eingestellt: schon gutgeschriebene Abhebungen kommen nicht noch einmal")
    func changedTargetDoesNotCreditAgain() async throws {
        let (dependencies, preferences, giro, cash) = try await automation()
        let useCase = MirrorCashWithdrawal(dependencies: dependencies)
        let withdrawal = txn("-100", account: giro.id, description: "GELDAUTOMAT 1")
        try await dependencies.transactionRepository.upsert([withdrawal])
        #expect(try await useCase.mirrorDetectedWithdrawals(in: [withdrawal]) == 1)

        preferences.setCashWithdrawalTargetAccountID(cash[1].id)
        #expect(try await useCase.mirrorDetectedWithdrawals(in: [withdrawal]) == 0)
        #expect(try await useCase.mirror(withdrawal, into: cash[1], sourceAccountName: "Giro") == .alreadyMirrored)
        #expect(try await credits(dependencies) == [100])
    }

    @Test("Gelöschte Gutschrift und selbst festgelegter Typ bleiben, wie der Nutzer sie wollte")
    func userDecisionWins() async throws {
        let (dependencies, _, giro, _) = try await automation()
        let useCase = MirrorCashWithdrawal(dependencies: dependencies)
        let mirrored = txn("-100", account: giro.id, description: "GELDAUTOMAT 1")
        let expense = txn("-60", account: giro.id, description: "GELDAUTOMAT 2")
        try await dependencies.transactionRepository.upsert([mirrored, expense])
        var annotation = TransactionAnnotation.legacyFallback(for: expense)
        annotation.manualKindOverride = .purchase
        try await dependencies.transactionAnnotationRepository.upsert([annotation])

        #expect(try await useCase.mirrorDetectedWithdrawals(in: [mirrored, expense]) == 1)
        var query = TransactionQuery()
        query.sources = [.manual]
        let credit = try #require(try await dependencies.transactionRepository.transactions(matching: query).first)
        try await dependencies.transactionRepository.deleteTransactions(ids: [credit.id])

        #expect(try await useCase.mirrorDetectedWithdrawals(in: [mirrored, expense]) == 0)
        #expect(try await credits(dependencies).isEmpty)
    }

    @Test("Zwei Geräte legen zur selben Abhebung dieselbe Gegenbuchung an")
    func devicesAgreeOnTheCredit() async throws {
        let withdrawal = txn("-100", account: UUID(), description: "GELDAUTOMAT 1")
        var ids: [UUID] = []
        for _ in 0..<2 {
            let (dependencies, _, _, cash) = try await automation()
            try await dependencies.transactionRepository.upsert([withdrawal])
            guard case .created(let credit) = try await MirrorCashWithdrawal(dependencies: dependencies)
                .mirror(withdrawal, into: cash[0], sourceAccountName: "Giro") else {
                Issue.record("Erwartet .created"); return
            }
            ids.append(credit.id)
        }
        #expect(ids[0] == ids[1])
    }
}
