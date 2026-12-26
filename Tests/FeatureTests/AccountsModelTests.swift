import Foundation
import Testing

@testable import FinanceTracker

@MainActor
@Suite("AccountsModel")
struct AccountsModelTests {
    private func makeModel() throws -> AccountsModel {
        let dependencies = try AppDependencies.inMemory()
        return AccountsModel(dependencies: dependencies)
    }

    private func connection(
        status: ConnectionStatus,
        consentExpiresAt: Date? = nil
    ) -> Connection {
        Connection(
            id: UUID(),
            userID: UUID(),
            provider: .enablebanking,
            providerConnectionID: "connection-id",
            institutionID: "institution-id",
            status: status,
            consentExpiresAt: consentExpiresAt,
            lastSuccessfulSyncAt: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    @Test("Aktive Verbindung wird als verbunden angezeigt")
    func activeConnectionStatus() throws {
        let model = try makeModel()
        let active = connection(status: .active, consentExpiresAt: Date().addingTimeInterval(86_400))

        #expect(model.connectionStatusLabel(for: active) == "Verbunden")
        #expect(!model.connectionNeedsReconnect(active))
    }

    @Test("Abgelaufene Zustimmung fordert Wiederverbinden trotz aktivem Status")
    func expiredConsentNeedsReconnect() throws {
        let model = try makeModel()
        let now = Date()
        let expired = connection(status: .active, consentExpiresAt: now.addingTimeInterval(-1))

        #expect(model.connectionStatusLabel(for: expired, now: now) == "Zustimmung abgelaufen")
        #expect(model.connectionNeedsReconnect(expired, now: now))
    }

    @Test("Widerrufene Verbindung fordert Wiederverbinden")
    func revokedConnectionNeedsReconnect() throws {
        let model = try makeModel()
        let revoked = connection(status: .revoked)

        #expect(model.connectionStatusLabel(for: revoked) == "Zugriff widerrufen")
        #expect(model.connectionNeedsReconnect(revoked))
    }

    @Test("Kontodetails trennen Währungen, laden Kategorien und übernehmen Nutzernotizen")
    func accountDetailSemantics() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        let category = Category(name: "Lebensmittel", systemIconName: "basket")
        try await dependencies.accountRepository.upsert([account])
        try await dependencies.categoryRepository.upsert([category])
        let purchase = Transaction(accountID: account.id, source: .manual, kind: .purchase,
            amount: Money(amount: -40, currency: .eur), categoryID: category.id,
            excludedFromAnalytics: true)
        let refund = Transaction(accountID: account.id, source: .manual, kind: .refund,
            amount: Money(amount: 15, currency: .eur))
        let foreign = Transaction(accountID: account.id, source: .manual,
            amount: Money(amount: -100, currency: .usd))
        let reversed = Transaction(accountID: account.id, source: .manual, status: .reversed,
            amount: Money(amount: -200, currency: .eur))
        let otherAccount = Transaction(accountID: UUID(), source: .manual,
            amount: Money(amount: -300, currency: .eur))
        try await dependencies.transactionRepository.upsert([purchase, refund, foreign, reversed, otherAccount])
        try await dependencies.transactionAnnotationRepository.upsert([
            TransactionAnnotation(transactionID: purchase.id, note: "Privat")
        ])
        let model = AccountDetailModel(account: account, dependencies: dependencies)
        await model.load()
        #expect(model.loadState.failureMessage == nil)
        #expect(!model.loadState.isLoading)
        #expect(model.netMovement == -25)
        #expect(model.transactionCount == 3)
        #expect(model.foreignCurrencies == [.usd])
        let loaded = try #require(model.transactions.first { $0.id == purchase.id })
        #expect(model.category(for: loaded)?.id == category.id)
        #expect(loaded.note == "Privat")
    }

    @Test("Kontodetail zeigt denselben Stand wie die Kontenliste: gemeldeter Stand vor Anfangsbestand")
    func accountDetailUsesReportedBalance() async throws {
        let dependencies = try AppDependencies.inMemory()
        let reportedAt = Date(timeIntervalSince1970: 1_780_000_000)
        // Bankkonto mit gemeldetem Stand und zusätzlich einem (älteren)
        // Anfangsbestand; ein zweites nur mit gemeldetem Stand.
        let both = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking,
            openingBalance: 500, openingBalanceDate: reportedAt.addingTimeInterval(-30 * 86_400))
        let reportedOnly = Account(name: "Tagesgeld", type: .savings, currency: .eur, source: .openBanking)
        try await dependencies.accountRepository.upsert([both, reportedOnly])
        for account in [both, reportedOnly] {
            try await dependencies.accountRepository.saveReportedBalance(
                ReportedBalance(amount: Money(amount: 1000, currency: .eur), asOf: reportedAt, source: .bank),
                accountID: account.id
            )
        }
        func booking(_ account: Account, _ amount: Decimal, offsetDays: Double) -> Transaction {
            Transaction(accountID: account.id, source: .openBanking, kind: .purchase,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: reportedAt.addingTimeInterval(offsetDays * 86_400))
        }
        try await dependencies.transactionRepository.upsert([
            booking(both, -70, offsetDays: -10),      // steckt im gemeldeten Stand
            booking(both, -40, offsetDays: 1),        // danach gebucht
            booking(reportedOnly, 25, offsetDays: 2)
        ])

        let list = AccountsModel(dependencies: dependencies)
        await list.load()

        for account in [both, reportedOnly] {
            let detail = AccountDetailModel(account: account, dependencies: dependencies)
            await detail.load()
            let listed = try #require(list.accounts.first { $0.id == account.id })
            #expect(detail.loadState.failureMessage == nil)
            #expect(detail.balanceResult?.amount == listed.balance?.amount)
        }
        let bothDetail = AccountDetailModel(account: both, dependencies: dependencies)
        await bothDetail.load()
        #expect(bothDetail.balanceResult?.amount == 960)
    }

    @Test("Stand festlegen: der genannte Stand erscheint in der Liste, Buchungen des Tages eingerechnet")
    func setBalanceShowsEnteredBalance() async throws {
        let dependencies = try AppDependencies.inMemory()
        let calendar = Calendar.current
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 15))!
        let cash = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([cash])
        func booking(_ amount: Decimal, hoursAgo: Double) -> Transaction {
            Transaction(accountID: cash.id, source: .manual, kind: .purchase,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: today.addingTimeInterval(-hoursAgo * 3600))
        }
        try await dependencies.transactionRepository.upsert([
            booking(-12, hoursAgo: 3),      // heute
            booking(-8, hoursAgo: 6),       // heute
            booking(-50, hoursAgo: 40)      // vorgestern, steckt im Stand
        ])
        let model = AccountsModel(dependencies: dependencies)
        await model.load()
        #expect(model.accounts.first?.balance == nil)

        // Im Geldbeutel sind heute Abend 80 €.
        await model.setBalance(80, for: cash, on: today)

        let summary = try #require(model.accounts.first)
        #expect(summary.balance?.amount == 80)
        #expect(summary.balanceBasis == .openingBalance)
        let stored = try #require(await dependencies.accountRepository.account(id: cash.id))
        #expect(stored.openingBalance == 100)
        #expect(stored.openingBalanceDate == calendar.startOfDay(for: today))

        // Eine spätere Buchung verändert den Stand weiter.
        try await dependencies.transactionRepository.upsert([
            Transaction(accountID: cash.id, source: .manual, kind: .purchase,
                amount: Money(amount: -5, currency: .eur), bookedAt: today.addingTimeInterval(86_400))
        ])
        await model.load()
        #expect(model.accounts.first?.balance?.amount == 75)
    }

    @Test("Kontokennung bevorzugt maskierte Bankdaten und unterscheidet gleichnamige Konten")
    func accountIdentifiers() {
        var account = Account(name: "Max Mustermann", type: .checking, currency: .eur,
            maskedIdentifier: "  Max Mustermann  ", source: .openBanking)
        #expect(account.presentationIdentifier == "Referenz " + account.id.uuidString.prefix(8))
        account.maskedIdentifier = "AT••1234"
        #expect(account.presentationIdentifier == "AT••1234")
        account.ibanLast4 = "9876"
        #expect(account.presentationIdentifier == "•••• 9876")
    }

    @Test("Mobile Zeilen: Reihenfolge, stabiler Share-Index bei Ausgeblendeten/Negativen, Umrechnung, fehlender Kurs, Ausschluss und fehlender Stand")
    func mobileRowsOrderShareIndexAndConversion() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            fxRateProvider: FixedRates(eurPerUnit: [.usd: Decimal(9) / 10])
        )
        let giro = Account(name: "Giro", type: .checking, currency: .eur, source: .manual, openingBalance: 3000)
        let hiddenReserve = Account(name: "Reserve", type: .savings, currency: .eur, source: .manual, openingBalance: 2000, isHiddenInList: true)
        let usd = Account(name: "USD-Konto", type: .checking, currency: .usd, source: .manual, openingBalance: 1000)
        let card = Account(name: "Kreditkarte", type: .creditCard, currency: .eur, source: .manual, openingBalance: -400)
        let chf = Account(name: "Franken", type: .checking, currency: CurrencyCode("CHF"), source: .manual, openingBalance: 500)
        let excluded = Account(name: "Depot-Cash", type: .checking, currency: .eur, source: .manual, openingBalance: 1500, excludedFromTotal: true)
        let cash = Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
        let disconnected = Account(name: "Getrennt", type: .checking, currency: .eur, source: .openBanking, isActive: false, openingBalance: 9000)
        try await dependencies.accountRepository.upsert([
            giro, hiddenReserve, usd, card, chf, excluded, cash, disconnected
        ])

        let model = AccountsModel(dependencies: dependencies)
        await model.load()

        #expect(model.liquidity != nil)
        #expect(model.listRows.map(\.summary.account.name) == [
            "Giro", "USD-Konto", "Kreditkarte", "Franken", "Depot-Cash", "Bargeld"
        ])
        #expect(model.hiddenListRows.map(\.summary.account.name) == ["Reserve"])

        // Jedes Konto trägt seine feste Farbe, auch ausgeblendet, negativ
        // oder nicht im Anteilsbalken; bis acht Konten sind sie verschieden.
        let rows = model.listRows + model.hiddenListRows
        #expect(rows.allSatisfy { $0.colorToken == model.accountColors[$0.summary.account.id] })
        #expect(Set(rows.map(\.colorToken)).count == rows.count)
        #expect(!rows.map(\.colorToken).contains(.gray))

        // Umrechnung nur bei Share.isConverted.
        #expect(model.listRows.map(\.converted) == [
            nil, Money(amount: 900, currency: .eur), nil, nil, nil, nil
        ])
        #expect(model.listRows.map(\.isUnconvertible) == [false, false, false, true, false, false])
        #expect(model.listRows.map(\.isExcluded) == [false, false, false, false, true, false])
        #expect(model.listRows.last?.sourceText == nil)
        #expect(model.listRows.first?.sourceText == "Aus Anfangsbestand")
        #expect(model.omittedNames == ["Franken", "Depot-Cash", "Bargeld"])

        // Tooltip des Balkens: nur Guthaben, in Balkenreihenfolge.
        let liquidity = try #require(model.liquidity)
        let shares = LiquidityPresentation.shareText(liquidity).split(separator: "\n")
        #expect(shares.count == 3)
        #expect(zip(shares, ["Giro 51", "Reserve 34", "USD-Konto 15"]).allSatisfy { $0.hasPrefix($1) })
    }

    @Test("Mobile Zeilen ohne einfließendes Konto: liquidity nil, keine Omitted-Namen, aber alle Konten mit richtiger Kennzeichnung")
    func mobileRowsWhenNoAccountInLiquidity() async throws {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: .eur,
            fxRateProvider: FixedRates(eurPerUnit: [:])
        )
        let chf = Account(name: "Franken", type: .checking, currency: CurrencyCode("CHF"), source: .manual, openingBalance: 500)
        let excludedWithBalance = Account(name: "Ausgeschlossen", type: .checking, currency: .eur, source: .manual, openingBalance: 800, excludedFromTotal: true)
        let excludedWithoutBalance = Account(name: "Ausgeschlossen Leer", type: .checking, currency: .eur, source: .manual, excludedFromTotal: true)
        let cash = Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([
            chf, excludedWithBalance, excludedWithoutBalance, cash
        ])

        let model = AccountsModel(dependencies: dependencies)
        await model.load()

        #expect(model.liquidity == nil)
        #expect(model.omittedNames.isEmpty)
        #expect(model.listRows.map(\.summary.account.name) == [
            "Franken", "Ausgeschlossen", "Bargeld", "Ausgeschlossen Leer"
        ])
        #expect(Set(model.listRows.map(\.colorToken)).count == 4)
        #expect(model.listRows.map(\.isUnconvertible) == [true, false, false, false])
        #expect(model.listRows.map(\.isExcluded) == [false, true, false, true])
        #expect(model.listRows[0].sourceText == "Aus Anfangsbestand")
        #expect(model.listRows[1].sourceText == "Aus Anfangsbestand")
        #expect(model.listRows[2].sourceText == nil)
        #expect(model.listRows[3].sourceText == nil)
    }

    @Test("Mobile Zeilen wenn alle Konten keinen Stand haben")
    func mobileRowsWhenAllAccountsWithoutBalance() async throws {
        let dependencies = try AppDependencies.inMemory()
        let visible = Account(name: "Bargeld", type: .cash, currency: .eur, source: .manual)
        let hidden = Account(name: "Alt", type: .checking, currency: .eur, source: .manual, isHiddenInList: true)
        try await dependencies.accountRepository.upsert([visible, hidden])

        let model = AccountsModel(dependencies: dependencies)
        await model.load()

        #expect(model.liquidity == nil)
        #expect(model.omittedNames.isEmpty)
        #expect(model.listRows.count == 1)
        #expect(model.hiddenListRows.count == 1)
        for row in model.listRows + model.hiddenListRows {
            #expect(row.colorToken != .gray)
            #expect(row.converted == nil)
            #expect(!row.isUnconvertible)
            #expect(!row.isExcluded)
            #expect(row.sourceText == nil)
        }
    }

    @Test("Mobile Zeilen erkennen Namensgleichheit und formatieren Herkunft ohne Beträge")
    func mobileRowsDuplicateNamesAndSourceTexts() async throws {
        let dependencies = try AppDependencies.inMemory()
        let giroA = Account(name: "Giro", type: .checking, currency: .eur, ibanLast4: "1111", source: .openBanking)
        let giroB = Account(name: " giro ", type: .checking, currency: .eur, ibanLast4: "2222", source: .csvImport, isHiddenInList: true)
        let savings = Account(name: "Tagesgeld", type: .savings, currency: .eur, source: .manual, openingBalance: 500)
        try await dependencies.accountRepository.upsert([giroA, giroB, savings])

        let calendar = Calendar.berlin
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 22, minute: 0))!
        let todayReport = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 21, minute: 56))!
        let earlierReport = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10, minute: 0))!

        try await dependencies.accountRepository.saveReportedBalance(
            ReportedBalance(amount: Money(amount: 1234, currency: .eur), asOf: todayReport, source: .bank),
            accountID: giroA.id
        )
        try await dependencies.accountRepository.saveReportedBalance(
            ReportedBalance(amount: Money(amount: 567, currency: .eur), asOf: earlierReport, source: .file),
            accountID: giroB.id
        )

        let model = AccountsModel(dependencies: dependencies)
        await model.load()

        let visibleGiro = try #require(model.listRows.first { $0.id == giroA.id })
        let hiddenGiro = try #require(model.hiddenListRows.first { $0.id == giroB.id })
        let uniqueSavings = try #require(model.listRows.first { $0.id == savings.id })

        #expect(visibleGiro.needsIdentifier)
        #expect(hiddenGiro.needsIdentifier)
        #expect(!uniqueSavings.needsIdentifier)

        let bankText = try #require(AccountsModel.listSourceText(for: visibleGiro.summary, now: now, calendar: calendar))
        let fileText = try #require(AccountsModel.listSourceText(for: hiddenGiro.summary, now: now, calendar: calendar))
        let openingText = try #require(AccountsModel.listSourceText(for: uniqueSavings.summary, now: now, calendar: calendar))

        #expect(bankText.hasPrefix("Bank · heute, "))
        #expect(!bankText.contains("1234") && !bankText.contains("€"))
        #expect(fileText.hasPrefix("Auszug · "))
        #expect(!fileText.contains("heute") && !fileText.contains("567") && !fileText.contains("€"))
        #expect(openingText == "Aus Anfangsbestand")
    }

    @Test("Letzte Transaktionen stehen nach dem angezeigten Datum, auch vorgemerkte")
    func accountDetailSortsByDisplayDate() async throws {
        let dependencies = try AppDependencies.inMemory()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let importedAt = Date(timeIntervalSince1970: 1_790_000_000)
        // Heute importiert, aber drei Wochen alt.
        let pending = Transaction(accountID: account.id, source: .manual, status: .pending,
            amount: Money(amount: -1, currency: .eur),
            authorizedAt: importedAt.addingTimeInterval(-21 * 86_400), createdAt: importedAt)
        let booked = Transaction(accountID: account.id, source: .manual, status: .booked,
            amount: Money(amount: -2, currency: .eur),
            bookedAt: importedAt.addingTimeInterval(-2 * 86_400), createdAt: importedAt)
        try await dependencies.transactionRepository.upsert([pending, booked])

        let model = AccountDetailModel(account: account, dependencies: dependencies)
        await model.load()

        #expect(model.transactions.map(\.id) == [booked.id, pending.id])
    }
}
