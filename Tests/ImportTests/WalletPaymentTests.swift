import Foundation
import Testing

@testable import FinanceTracker

@Suite("WalletAmountParser")
struct WalletAmountParserTests {
    @Test("Parst deutsche, englische, typografische und Fremdwährungs-Formate exakt als Decimal")
    func parsesValidFormats() throws {
        #expect(try WalletAmountParser.parse(text: "12,50 €", fallbackCurrency: .eur) == Money(amount: Decimal(string: "12.50")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "12,50\u{00A0}€", fallbackCurrency: .eur) == Money(amount: Decimal(string: "12.50")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "€ 12,50", fallbackCurrency: .usd) == Money(amount: Decimal(string: "12.50")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "1.234,56 €", fallbackCurrency: .eur) == Money(amount: Decimal(string: "1234.56")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "-€12.50", fallbackCurrency: .eur) == Money(amount: Decimal(string: "12.50")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "USD 7.44", fallbackCurrency: .eur) == Money(amount: Decimal(string: "7.44")!, currency: .usd))
        #expect(try WalletAmountParser.parse(text: "7,44 $", fallbackCurrency: .eur) == Money(amount: Decimal(string: "7.44")!, currency: .usd))
        #expect(try WalletAmountParser.parse(text: "$12.50", fallbackCurrency: CurrencyCode("CAD")) == Money(amount: Decimal(string: "12.50")!, currency: CurrencyCode("CAD")))
        #expect(try WalletAmountParser.parse(text: "CHF 1'234.50", fallbackCurrency: .eur) == Money(amount: Decimal(string: "1234.50")!, currency: CurrencyCode("CHF")))
        #expect(try WalletAmountParser.parse(text: "CHF 1’234.50", fallbackCurrency: .eur) == Money(amount: Decimal(string: "1234.50")!, currency: CurrencyCode("CHF")))
        #expect(try WalletAmountParser.parse(text: "¥1,234", fallbackCurrency: .eur) == Money(amount: 1234, currency: CurrencyCode("JPY")))
        #expect(try WalletAmountParser.parse(text: "125,00 kr", fallbackCurrency: CurrencyCode("SEK")) == Money(amount: 125, currency: CurrencyCode("SEK")))
        #expect(try WalletAmountParser.parse(text: "12,5", fallbackCurrency: .eur) == Money(amount: Decimal(string: "12.5")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "1 234,50 €", fallbackCurrency: .eur) == Money(amount: Decimal(string: "1234.50")!, currency: .eur))
        #expect(try WalletAmountParser.parse(text: "0,125", fallbackCurrency: .eur) == Money(amount: Decimal(string: "0.125")!, currency: .eur))
    }

    @Test("Lehnt leere, nicht-positive, kaputte, mehrdeutige und ungültig getrennte Beträge strikt ab")
    func rejectsInvalidAndAmbiguousAmounts() {
        #expect(throws: WalletAmountParseError.empty) {
            try WalletAmountParser.parse(text: "   ", fallbackCurrency: .eur)
        }
        #expect(throws: WalletAmountParseError.nonPositive) {
            try WalletAmountParser.parse(text: "0,00 €", fallbackCurrency: .eur)
        }
        #expect(throws: WalletAmountParseError.ambiguousFormat("1.234")) {
            try WalletAmountParser.parse(text: "1.234", fallbackCurrency: .eur)
        }
        #expect(throws: WalletAmountParseError.unparseable("12 50 €")) {
            try WalletAmountParser.parse(text: "12 50 €", fallbackCurrency: .eur)
        }
        #expect(throws: WalletAmountParseError.unparseable("abc")) {
            try WalletAmountParser.parse(text: "abc", fallbackCurrency: .eur)
        }
    }
}

@Suite("WalletNotificationParser")
struct WalletNotificationParserTests {
    @Test("Extrahiert Betrag und Händler aus deutschen und englischen Push-Mitteilungen")
    func parsesPaymentNotifications() throws {
        let tr = try WalletNotificationParser.parse(
            title: "Trade Republic",
            body: "Du hast 12,50 € bei REWE ausgegeben.",
            fallbackCurrency: .eur
        )
        #expect(tr == .payment(amount: Money(amount: Decimal(string: "12.50")!, currency: .eur), merchant: "REWE"))

        let wallet = try WalletNotificationParser.parse(
            title: "Bäckerei Müller",
            body: "4,50 €",
            fallbackCurrency: .eur
        )
        #expect(wallet == .payment(amount: Money(amount: Decimal(string: "4.50")!, currency: .eur), merchant: "Bäckerei Müller"))

        let foreign = try WalletNotificationParser.parse(
            title: "Card Payment",
            body: "You spent $7.44 at Uber using Apple Pay",
            fallbackCurrency: .eur
        )
        #expect(foreign == .payment(amount: Money(amount: Decimal(string: "7.44")!, currency: .usd), merchant: "Uber"))

        // Betrag hinter Händler und Präposition „über“ dürfen nicht im Händlernamen landen.
        let amountAfterMerchant = try WalletNotificationParser.parse(
            title: "Kartenzahlung",
            body: "Du hast bei REWE 12,50 € bezahlt",
            fallbackCurrency: .eur
        )
        #expect(amountAfterMerchant == .payment(amount: Money(amount: Decimal(string: "12.50")!, currency: .eur), merchant: "REWE"))

        let withUeber = try WalletNotificationParser.parse(
            title: "Revolut",
            body: "Zahlung bei DM über 12,50 €",
            fallbackCurrency: .eur
        )
        #expect(withUeber == .payment(amount: Money(amount: Decimal(string: "12.50")!, currency: .eur), merchant: "DM"))

        // „Pinterest“ darf nicht durch „interest“ blockiert werden (Wortgrenzen!).
        let pinterest = try WalletNotificationParser.parse(
            title: "N26",
            body: "12,50 € bei Pinterest ausgegeben",
            fallbackCurrency: .eur
        )
        #expect(pinterest == .payment(amount: Money(amount: Decimal(string: "12.50")!, currency: .eur), merchant: "Pinterest"))

        // Ziffern vor dem Betrag („Lidl 5 123,45 €“, „Karte 1234 12,50 €“) bleiben getrennt.
        let storeNumber = try WalletNotificationParser.parse(
            title: "Wallet",
            body: "Lidl 5 123,45 € bezahlt",
            fallbackCurrency: .eur
        )
        #expect(storeNumber == .payment(amount: Money(amount: Decimal(string: "123.45")!, currency: .eur), merchant: nil))

        let cardDigits = try WalletNotificationParser.parse(
            title: "Wallet",
            body: "Karte 1234 12,50 € bezahlt",
            fallbackCurrency: .eur
        )
        #expect(cardDigits == .payment(amount: Money(amount: Decimal(string: "12.50")!, currency: .eur), merchant: nil))
    }

    @Test("Ignoriert abgelehnte Zahlungen, Erstattungen, Eingänge, Kontostand und Freigaben")
    func ignoresNonPurchaseNotifications() throws {
        let ignoredSamples: [(String, String)] = [
            ("Trade Republic", "Deine Zahlung über 12,50 € bei REWE wurde abgelehnt."),
            ("Wallet", "Rückerstattung über 19,90 € erhalten"),
            ("Trade Republic", "You received 50.00 EUR"),
            ("Trade Republic", "Geldeingang: 500,00 € von Arbeitgeber"),
            ("N26", "Max hat dir 50,00 € gesendet"),
            ("Trade Republic", "REWE hat dir 12,50 € zurückerstattet"),
            ("DKB", "Deine Zahlung über 12,50 € konnte nicht ausgeführt werden"),
            ("Trade Republic", "Dein Kontostand beträgt 1.200,00 €"),
            ("Trade Republic", "Bitte bestätige deine Zahlung über 12,50 €")
        ]
        for (title, body) in ignoredSamples {
            #expect(try WalletNotificationParser.parse(
                title: title,
                body: body,
                fallbackCurrency: .eur
            ) == .ignoredNonPurchase, "Erwartete Ignorieren für: \(body)")
        }
    }
}

@Suite("WalletAccountMatcher")
struct WalletAccountMatcherTests {
    @Test("Ordnet eindeutige Kartennamen oder Endziffern zu und rät bei Mehrdeutigkeit oder Kurztexten nie")
    func matchesUnambiguousCardOrRejectsAmbiguous() {
        let tr = Account(name: "Trade Republic", type: .checking, currency: .eur, maskedIdentifier: "•••• 1234", source: .openBanking)
        let dkb = Account(name: "DKB Visa", type: .creditCard, currency: .eur, source: .openBanking)
        let db = Account(name: "Deutsche Bank", type: .checking, currency: .eur, source: .openBanking)
        let crypto = Account(name: "Krypto-Karte", type: .cryptoCard, currency: .eur, maskedIdentifier: "•••• 0716", source: .csvImport)
        let revEUR = Account(name: "Revolut EUR", type: .checking, currency: .eur, source: .csvImport)
        let revUSD = Account(name: "Revolut USD", type: .checking, currency: .usd, source: .csvImport)
        let accounts = [tr, dkb, db, crypto, revEUR, revUSD]

        #expect(WalletAccountMatcher.matchAccount(for: "Trade Republic Visa", among: accounts)?.id == tr.id)
        #expect(WalletAccountMatcher.matchAccount(for: "Visa •••• 0716", among: accounts)?.id == crypto.id)
        #expect(WalletAccountMatcher.matchAccount(for: "Revolut Card", among: accounts) == nil)
        #expect(WalletAccountMatcher.matchAccount(for: "Visa", among: accounts) == nil)
        #expect(WalletAccountMatcher.matchAccount(for: "a", among: accounts) == nil)
        #expect(WalletAccountMatcher.matchAccount(for: "Deutsche Kreditbank Visa", among: accounts) == nil)
    }
}

@Suite("WalletPaymentE2E")
struct WalletPaymentTests {
    private func makeFixture() async throws -> (AppDependencies, Account, FinanceTracker.Category, FinanceTracker.Category) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: "Trade Republic", type: .checking, currency: .eur, source: .openBanking)
        let groceries = FinanceTracker.Category(name: "Lebensmittel", systemIconName: "cart")
        let dining = FinanceTracker.Category(name: "Restaurants", systemIconName: "fork.knife")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([groceries, dining])
        try await dependencies.ruleRepository.upsert([
            CategoryRule(priority: 10, condition: .merchantContains("rewe"), categoryID: groceries.id)
        ])
        return (dependencies, account, groceries, dining)
    }

    private func makeUseCase(_ dependencies: AppDependencies) -> RecordWalletPayment {
        RecordWalletPayment(
            accountRepository: dependencies.accountRepository,
            transactionRepository: dependencies.transactionRepository,
            categoryRepository: dependencies.categoryRepository,
            ruleRepository: dependencies.ruleRepository,
            merchantRepository: dependencies.merchantRepository,
            importBatchRepository: dependencies.importBatchRepository,
            gate: dependencies.walletPaymentGate
        )
    }

    @Test("Gleichzeitige Doppelauslösung wird atomar abgefangen, 2× Kaffee 5 Min. später bleibt erhalten")
    func serializesConcurrentDuplicateTriggersAndAllowsSecondCoffee() async throws {
        let (dependencies, account, groceries, _) = try await makeFixture()
        let useCase = makeUseCase(dependencies)
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)

        let outcomes = try await withThrowingTaskGroup(of: RecordWalletPaymentOutcome.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await useCase.execute(.init(
                        accountID: account.id,
                        amountText: "4,50 €",
                        merchant: "REWE Markt",
                        cardName: "Trade Republic Visa",
                        occurredAt: t0
                    ))
                }
            }
            var results: [RecordWalletPaymentOutcome] = []
            for try await outcome in group {
                results.append(outcome)
            }
            return results
        }

        let recordedCount = outcomes.filter {
            if case .recorded = $0 { return true }
            return false
        }.count
        let duplicateCount = outcomes.filter {
            if case .duplicateTrigger = $0 { return true }
            return false
        }.count
        #expect(recordedCount == 1)
        #expect(duplicateCount == 3)

        // Zweiter echter Kauf 5 Minuten später -> wird normal als zweite Buchung angelegt.
        let second = try await useCase.execute(.init(
            accountID: account.id,
            amountText: "4,50 €",
            merchant: "REWE Markt",
            cardName: "Trade Republic Visa",
            occurredAt: t0.addingTimeInterval(300)
        ))
        guard case .recorded(let secondTxn, _) = second else {
            Issue.record("Zweiter echter Kauf erwartet")
            return
        }
        #expect(secondTxn.categoryID == groceries.id)

        let all = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(all.count == 2)
    }

    @Test("Wiederholungskäufe an Tag 1, 2 und 6 bleiben drei getrennte Buchungen")
    func repeatPurchasesAcrossDaysAreNotSwallowed() async throws {
        let (dependencies, account, _, _) = try await makeFixture()
        let useCase = makeUseCase(dependencies)
        let day1 = Date(timeIntervalSince1970: 1_790_000_000)
        let day2 = day1.addingTimeInterval(24 * 3600)
        let day6 = day1.addingTimeInterval(5 * 24 * 3600)

        // Tag 1: Tap + Bankbuchung (am Tag 2 gebucht, bereits abgeglichen).
        _ = try await useCase.execute(.init(accountID: account.id, amountText: "4,50 €", merchant: "Bäckerei", occurredAt: day1))
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )
        _ = try await pipeline.commitParsedTransactions(
            [ImportedTransaction(
                externalID: "eb-bakery-1",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-4.50")!, currency: .eur),
                bookedAt: day2,
                authorizedAt: nil,
                rawDescription: "BÄCKEREI",
                rawMerchantName: "BÄCKEREI"
            )],
            source: .openBanking,
            providerIdentifier: "enablebanking",
            into: account.id
        )

        // Tag 2 und Tag 6: neue Käufe über denselben Betrag beim selben Händler.
        let buyDay2 = try await useCase.execute(.init(accountID: account.id, amountText: "4,50 €", merchant: "Bäckerei", occurredAt: day2))
        let buyDay6 = try await useCase.execute(.init(accountID: account.id, amountText: "4,50 €", merchant: "Bäckerei", occurredAt: day6))

        guard case .recorded = buyDay2, case .recorded = buyDay6 else {
            Issue.record("Wiederholungskäufe an Tag 2 und Tag 6 müssen neu erfasst werden")
            return
        }

        // Auch ReconcileWalletPayments darf Tag 6 nicht wegen Tag 1 löschen.
        let wronglyReconciled = try await ReconcileWalletPayments(
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository
        ).run()
        #expect(wronglyReconciled == 0)

        let all = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(all.count == 3)
    }

    @Test("iOS-27-Mitteilungstext erfasst Online-Zahlung und ignoriert abgelehnte Mitteilung")
    func recordsFromNotificationTextAndIgnoresDeclined() async throws {
        let (dependencies, account, groceries, _) = try await makeFixture()
        let useCase = makeUseCase(dependencies)
        let t0 = Date(timeIntervalSince1970: 1_790_100_000)

        let outcome = try await useCase.execute(.init(
            accountID: account.id,
            notificationText: "Du hast 14,90 € bei REWE online bezahlt.",
            merchant: "Trade Republic",
            occurredAt: t0
        ))
        guard case .recorded(let txn, _) = outcome else {
            Issue.record("Buchung aus Mitteilungstext erwartet")
            return
        }
        #expect(txn.amount == Money(amount: Decimal(string: "-14.90")!, currency: .eur))
        #expect(txn.categoryID == groceries.id)

        let ignored = try await useCase.execute(.init(
            accountID: account.id,
            notificationText: "Zahlung über 14,90 € bei REWE abgelehnt.",
            merchant: "Trade Republic",
            occurredAt: t0.addingTimeInterval(200)
        ))
        #expect(ignored == .ignoredNotification(accountName: "Trade Republic"))

        // Auch mit zusätzlichem amountText oder ohne Konto bleibt eine abgelehnte Mitteilung ignoriert.
        let ignoredWithAmount = try await useCase.execute(.init(
            accountID: nil,
            amountText: "14,90 €",
            notificationText: "Zahlung über 14,90 € abgelehnt.",
            merchant: "Kartenzahlung",
            occurredAt: t0.addingTimeInterval(250)
        ))
        #expect(ignoredWithAmount == .ignoredNotification(accountName: nil))

        // Generischer Titel „Kartenzahlung“ darf NICHT als Händler gespeichert werden.
        let genericTitleOutcome = try await useCase.execute(.init(
            accountID: account.id,
            notificationText: "Du hast 8,20 € bezahlt.",
            merchant: "Kartenzahlung",
            occurredAt: t0.addingTimeInterval(400)
        ))
        guard case .recorded(let genericTxn, _) = genericTitleOutcome else {
            Issue.record("Buchung erwartet")
            return
        }
        #expect(genericTxn.rawMerchantName == nil)
        #expect(genericTxn.merchantDisplayName == nil)

        // NFC („REWE Markt GmbH“) + Push („REWE“) 3 Sekunden auseinander -> eine Buchung!
        let nfc = try await useCase.execute(.init(
            accountID: account.id,
            amountText: "9,99 €",
            merchant: "REWE Markt GmbH",
            occurredAt: t0.addingTimeInterval(1000)
        ))
        guard case .recorded(let nfcTxn, _) = nfc else {
            Issue.record("NFC-Buchung erwartet")
            return
        }
        let push3sLater = try await useCase.execute(.init(
            accountID: account.id,
            notificationText: "Du hast 9,99 € bei REWE bezahlt.",
            merchant: "Trade Republic",
            occurredAt: t0.addingTimeInterval(1003)
        ))
        guard case .duplicateTrigger(let dup, _) = push3sLater else {
            Issue.record("Doppel-Trigger zwischen NFC und Push erwartet")
            return
        }
        #expect(dup.id == nfcTxn.id)

        let all = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(all.count == 3)
    }

    @Test("Apple-Wallet-Mitteilung: Titel = Karte, Untertitel = Händler mit Ort, Text = Betrag", arguments: [
        ("Beispielkarte A", "Bistro Nord. Musterstadt, Musterstadt", "12,30\u{00A0}€", "-12.30", "Bistro Nord", "Bistro Nord"),
        ("Beispielkarte B", "Spar Gourmet. Musterstadt, Musterstadt", "45,60 €", "-45.60", "Spar Gourmet", "SPAR")
    ])
    func recordsAppleWalletNotification(
        title: String, subtitle: String, body: String,
        amount: String, rawMerchant: String, displayName: String
    ) async throws {
        let (dependencies, account, _, _) = try await makeFixture()
        let outcome = try await makeUseCase(dependencies).execute(.init(
            accountID: account.id, amountText: body, merchant: subtitle, cardName: title
        ))
        guard case .recorded(let txn, _) = outcome else {
            Issue.record("Buchung aus Wallet-Mitteilung erwartet")
            return
        }
        #expect(txn.amount == Money(amount: Decimal(string: amount)!, currency: .eur))
        #expect(txn.rawMerchantName == rawMerchant)
        #expect(txn.merchantDisplayName == displayName)
    }

    @Test("Ortskürzung lässt normale Händlernamen unverändert")
    func keepsMerchantsWithoutWalletLocation() {
        for name in ["REWE Markt GmbH", "Dr. Müller, Wien", "Amazon.de", "H&M"] {
            #expect(RecordWalletPayment.removingWalletLocation(name) == name)
        }
    }

    @Test("Wallet → Bankabruf (inkl. Fremdwährung USD auf EUR-Konto) führt ohne Duplikat zusammen")
    func reconcilesForeignCurrencyWalletPendingWithBankSync() async throws {
        let (dependencies, account, groceries, _) = try await makeFixture()
        let useCase = makeUseCase(dependencies)
        let tapDate = Date(timeIntervalSince1970: 1_790_000_000)

        let outcome = try await useCase.execute(.init(
            accountID: account.id,
            amountText: "USD 10.00",
            merchant: "Coffee Shop NYC",
            cardName: "Trade Republic Visa",
            occurredAt: tapDate
        ))
        guard case .recorded(var walletTxn, _) = outcome else {
            Issue.record("Wallet-Buchung erwartet")
            return
        }
        walletTxn.categoryID = groceries.id
        try await dependencies.transactionRepository.upsert([walletTxn])

        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )

        let bankImported = ImportedTransaction(
            externalID: "eb-tx-991",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-9.24")!, currency: .eur),
            bookedAt: tapDate.addingTimeInterval(2 * 24 * 3600),
            authorizedAt: tapDate,
            rawDescription: "COFFEE SHOP NYC US",
            rawMerchantName: "COFFEE SHOP NYC",
            originalAmount: Decimal(string: "10.00")!,
            originalCurrency: .usd
        )

        let result = try await pipeline.commitParsedTransactions(
            [bankImported],
            source: .openBanking,
            providerIdentifier: "enablebanking",
            into: account.id
        )
        #expect(result.importedCount == 0)
        #expect(result.updatedCount == 1)

        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(stored.count == 1)
        let merged = try #require(stored.first)
        #expect(merged.id == walletTxn.id)
        #expect(merged.source == .openBanking)
        #expect(merged.externalID == "eb-tx-991")
        #expect(merged.status == .booked)
        #expect(merged.amount == Money(amount: Decimal(string: "-9.24")!, currency: .eur))
        #expect(merged.categoryID == groceries.id)

        let snapshot = AnalyticsCalculator(baseCurrency: .eur).snapshot(transactions: stored, categories: [groceries])
        #expect(snapshot.totalSpending == Decimal(string: "9.24")!)
    }

    @Test("iCloud-Race: ReconcileWalletPayments behält Wallet-ID, Nutzerkategorie, Annotation & Ausschluss")
    func reconcilesICloudRacePreservingWalletIDAndAllUserData() async throws {
        let (dependencies, account, groceries, dining) = try await makeFixture()
        let tapDate = Date(timeIntervalSince1970: 1_790_000_000)

        // Mac hatte die Bankbuchung bereits mit automatischer Kategorie (`groceries`) abgerufen.
        let bankTxn = Transaction(
            accountID: account.id,
            source: .openBanking,
            externalID: "eb-tx-500",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-19.90")!, currency: .eur),
            bookedAt: tapDate.addingTimeInterval(24 * 3600),
            rawDescription: "REWE MARKT 123",
            rawMerchantName: "REWE MARKT 123",
            merchantDisplayName: "REWE",
            categoryID: groceries.id
        )
        // iPhone hat die Wallet-Vormerkung mit vom Nutzer gewählter Kategorie (`dining`),
        // Notiz, Ausschluss und Typ-Override eingespielt.
        let walletID = UUID()
        let walletTxn = Transaction(
            id: walletID,
            accountID: account.id,
            source: .manual,
            sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(walletID.uuidString)",
            status: .pending,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-19.90")!, currency: .eur),
            authorizedAt: tapDate,
            rawDescription: "REWE (Apple Pay)",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE",
            categoryID: dining.id,
            paymentMethod: .cardPresent
        )
        try await dependencies.transactionRepository.upsert([bankTxn, walletTxn])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(
                transactionID: walletID,
                note: "Team-Lunch",
                excludedFromAnalytics: true,
                manualKindOverride: .transfer
            )
        ])

        let reconciled = try await ReconcileWalletPayments(
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository
        ).run()
        #expect(reconciled == 1)

        let remaining = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(remaining.count == 1)
        let kept = try #require(remaining.first)
        // Wallet-ID bleibt erhalten (Belege/Splits/Overrides gehen nicht verloren).
        #expect(kept.id == walletID)
        #expect(kept.source == .openBanking)
        #expect(kept.externalID == "eb-tx-500")
        #expect(kept.status == .booked)
        // Nutzerkategorie gewinnt über automatische Bankkategorie (AGENTS #22).
        #expect(kept.categoryID == dining.id)

        let annotation = try #require(
            try await dependencies.transactionAnnotationRepository.annotation(transactionID: walletID)
        )
        #expect(annotation.note == "Team-Lunch")
        #expect(annotation.excludedFromAnalytics)
        #expect(annotation.manualKindOverride == .transfer)
    }

    @Test("Nicht bestätigt erscheint über echtes Repository nur bei abgedecktem Konto und lässt sich löschen")
    @MainActor
    func staleWalletPendingRequiresAuthoritativeCoverageAndCanBeDeleted() async throws {
        let (dependencies, bankAccount, groceries, _) = try await makeFixture()
        let manualAccount = Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([manualAccount])

        let now = Date()
        func walletPending(accountID: UUID, ageDays: Double) -> Transaction {
            let id = UUID()
            return Transaction(
                id: id,
                accountID: accountID,
                source: .manual,
                sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(id.uuidString)",
                status: .pending,
                kind: .purchase,
                amount: Money(amount: -12, currency: .eur),
                authorizedAt: now.addingTimeInterval(-ageDays * 24 * 3600),
                rawDescription: "Bäckerei",
                rawMerchantName: "Bäckerei",
                merchantDisplayName: "Bäckerei",
                categoryID: groceries.id,
                paymentMethod: .cardPresent
            )
        }

        let staleCovered = walletPending(accountID: bankAccount.id, ageDays: 12)
        let staleManualOnly = walletPending(accountID: manualAccount.id, ageDays: 12)
        let newerBankTxn = Transaction(
            accountID: bankAccount.id,
            source: .openBanking,
            externalID: "eb-newer",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -5, currency: .eur),
            bookedAt: now.addingTimeInterval(-2 * 24 * 3600),
            rawDescription: "Supermarkt",
            rawMerchantName: "Supermarkt",
            merchantDisplayName: "Supermarkt",
            categoryID: groceries.id
        )
        try await dependencies.transactionRepository.upsert([staleCovered, staleManualOnly, newerBankTxn])

        // Über die echte leichte Review-Projektion laden (prüft sourceFingerprint-Fix!).
        let candidates = try await dependencies.transactionRepository.reviewCandidateTransactions()
        let builder = ReviewQueueBuilder()
        let items = builder.buildItems(transactions: candidates, baseCurrency: .eur, now: now)
        #expect(items.filter { $0.reason == .unconfirmedPending }.map(\.transaction.id) == [staleCovered.id])

        let summary = builder.buildSummary(transactions: candidates, baseCurrency: .eur, now: now)
        #expect(summary.unconfirmedPendingCount == 1)

        // Über ReviewQueueModel löschen.
        let reviewModel = ReviewQueueModel(dependencies: dependencies)
        await reviewModel.load()
        let entry = try #require(reviewModel.entries.first { $0.id == staleCovered.id })
        #expect(entry.reasons.contains(.unconfirmedPending))
        await reviewModel.deleteUnconfirmedPending(entry)

        let afterDelete = try await dependencies.transactionRepository.transaction(id: staleCovered.id)
        #expect(afterDelete == nil)
    }

    @Test("AppBootstrapper versucht nach fehlgeschlagenem Hintergrundstart genau einmal erneut")
    @MainActor
    func bootstrapperRetriesAfterTransientFailure() async throws {
        let attempts = AttemptCounter()
        let bootstrapper = AppBootstrapper {
            if attempts.next() == 1 {
                throw AppBootstrapSimulatedError.simulatedStorageFailure
            }
            let store = try SwiftDataStore(inMemory: true)
            return AppDependencies.make(container: store.container, baseCurrency: .eur)
        }

        let resolved = try await bootstrapper.readyDependencies()
        #expect(resolved.baseCurrency == .eur)
        if case .ready = bootstrapper.state {
            // Erfolg: Zustand klebt nicht mehr auf `.failed`.
        } else {
            Issue.record("Erwartete `.ready` nach erfolgreichem Retry")
        }
    }

    @Test("Nach ReconcileWalletPayments bleibt ImportBatch intakt (Backup erfolgreich) und Bank-Splits überleben")
    func reconcilePreservesImportBatchForBackupAndBankSplits() async throws {
        let (dependencies, account, groceries, dining) = try await makeFixture()
        let tapDate = Date(timeIntervalSince1970: 1_790_200_000)

        // Bankbuchung als einzige Zeile ihres ImportBatch einspielen.
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )
        _ = try await pipeline.commitParsedTransactions(
            [ImportedTransaction(
                externalID: "eb-only-in-batch",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(string: "-25.00")!, currency: .eur),
                bookedAt: tapDate.addingTimeInterval(12 * 3600),
                authorizedAt: nil,
                rawDescription: "REWE MARKT",
                rawMerchantName: "REWE MARKT"
            )],
            source: .openBanking,
            providerIdentifier: "enablebanking",
            into: account.id
        )

        // Passende Wallet-Vormerkung kommt per iCloud nach.
        let walletID = UUID()
        let walletTxn = Transaction(
            id: walletID,
            accountID: account.id,
            source: .manual,
            sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(walletID.uuidString)",
            status: .pending,
            kind: .purchase,
            amount: Money(amount: Decimal(string: "-25.00")!, currency: .eur),
            authorizedAt: tapDate,
            rawDescription: "REWE",
            rawMerchantName: "REWE",
            merchantDisplayName: "REWE",
            categoryID: dining.id,
            paymentMethod: .cardPresent
        )
        try await dependencies.transactionRepository.upsert([walletTxn])

        let reconciled = try await ReconcileWalletPayments(
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository,
            splitRepository: dependencies.transactionSplitRepository,
            attachmentRepository: dependencies.transactionAttachmentRepository,
            sharedExpenseShareRepository: dependencies.sharedExpenseShareRepository,
            collectionOverrideRepository: dependencies.transactionCollectionOverrideRepository
        ).run()
        #expect(reconciled == 1)

        // Backup MUSS fehlerfrei gelingen (ImportBatch wurde nicht mitgelöscht!).
        let backup = try await BackupService.makeBackup(dependencies: dependencies)
        #expect(backup.transactions.count == 1)
        #expect(backup.importBatches.count == 1)

        // Fall 2: Bankzeile besitzt bereits 2 Splits -> Bank-ID und beide Splits bleiben erhalten.
        let splitBankID = UUID()
        let splitWalletID = UUID()
        let tapDate2 = tapDate.addingTimeInterval(10 * 24 * 3600)
        let splitBank = Transaction(
            id: splitBankID,
            accountID: account.id,
            source: .openBanking,
            externalID: "eb-split-1",
            status: .booked,
            kind: .purchase,
            amount: Money(amount: -30, currency: .eur),
            bookedAt: tapDate2.addingTimeInterval(3600),
            rawDescription: "LIDL",
            rawMerchantName: "LIDL",
            merchantDisplayName: "LIDL"
        )
        let splitWallet = Transaction(
            id: splitWalletID,
            accountID: account.id,
            source: .manual,
            sourceFingerprint: "\(WalletPaymentOrigin.fingerprintPrefix)\(splitWalletID.uuidString)",
            status: .pending,
            kind: .purchase,
            amount: Money(amount: -30, currency: .eur),
            authorizedAt: tapDate2,
            rawDescription: "LIDL",
            rawMerchantName: "LIDL",
            merchantDisplayName: "LIDL",
            paymentMethod: .cardPresent
        )
        try await dependencies.transactionRepository.upsert([splitBank, splitWallet])
        try await dependencies.transactionSplitRepository.replaceAll(parentTransactionID: splitBankID, with: [
            TransactionSplitLine(parentTransactionID: splitBankID, amount: -20, categoryID: groceries.id),
            TransactionSplitLine(parentTransactionID: splitBankID, amount: -10, categoryID: dining.id)
        ])

        let reconciled2 = try await ReconcileWalletPayments(
            transactionRepository: dependencies.transactionRepository,
            annotationRepository: dependencies.transactionAnnotationRepository,
            splitRepository: dependencies.transactionSplitRepository,
            attachmentRepository: dependencies.transactionAttachmentRepository,
            sharedExpenseShareRepository: dependencies.sharedExpenseShareRepository,
            collectionOverrideRepository: dependencies.transactionCollectionOverrideRepository
        ).run()
        #expect(reconciled2 == 1)

        let keptSplits = try await dependencies.transactionSplitRepository.splitLines(parentTransactionID: splitBankID)
        #expect(keptSplits.count == 2)
        #expect(try await dependencies.transactionRepository.transaction(id: splitWalletID) == nil)

        // Analysefilter „Datei-Import“ umfasst alle CSV-Quellen.
        #expect(TransactionSource.genericCSV.filterQuerySources == [.genericCSV, .legacyCardExportCSV, .legacyCardStatementCSV])
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
