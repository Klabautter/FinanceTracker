import Foundation
import Testing

@testable import FinanceTracker

@Suite("WalletCapture")
struct WalletCaptureTests {
    private let paidAt = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeFixture(accountName: String = "Reisekonto") async throws -> (AppDependencies, Account) {
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        let account = Account(name: accountName, type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        return (dependencies, account)
    }

    private func walletInput(
        card: String? = "Beispielkarte", body: String = "12,30 €", at date: Date? = nil, accountID: UUID? = nil
    ) -> RecordWalletPayment.Input {
        .init(
            accountID: accountID, notificationText: body, merchant: "Bistro Nord. Musterstadt, Musterstadt",
            cardName: card, occurredAt: date ?? paidAt
        )
    }

    private func transactions(_ dependencies: AppDependencies) async throws -> [Transaction] {
        try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
    }

    @Test("Unbekannte Karte bucht nichts, bleibt im Protokoll und wird nach der Zuordnung genau einmal nachgebucht")
    func assignsAndBooksWaitingPayments() async throws {
        let (dependencies, account) = try await makeFixture()
        let capture = CaptureWalletPayment(dependencies: dependencies)

        #expect(try await capture.execute(walletInput()) == .unknownCard("Beispielkarte"))
        #expect(try await capture.execute(walletInput(body: "4,00 €", at: paidAt.addingTimeInterval(600))) == .unknownCard("Beispielkarte"))
        _ = try await capture.execute(walletInput(card: "Andere Karte", at: paidAt.addingTimeInterval(900)))
        #expect(try await transactions(dependencies).isEmpty)

        try await capture.assign(cardTitle: "BEISPIELKARTE", to: account.id)
        try await capture.assign(cardTitle: "Beispielkarte", to: account.id)

        let booked = try await transactions(dependencies).sorted { $0.displayDate < $1.displayDate }
        #expect(booked.map(\.amount.amount) == [Decimal(string: "-12.30")!, -4])
        #expect(booked.first?.authorizedAt == paidAt)
        #expect(booked.first?.rawMerchantName == "Bistro Nord")
        let entries = try await dependencies.walletCaptureStore.entries()
        #expect(entries.map(\.status) == [.unknownCard, .recorded, .recorded])
        #expect(entries.last?.accountName == "Reisekonto")

        // Die nächste Zahlung derselben Karte bucht direkt.
        guard case .processed(.recorded) = try await capture.execute(walletInput(at: paidAt.addingTimeInterval(5000))) else {
            Issue.record("Direkte Buchung erwartet")
            return
        }
    }

    @Test("Zuordnung des Nutzers geht vor dem Kontonamen; ein gelöschtes Konto zählt als nicht zugeordnet")
    func linkPrecedence() async throws {
        let (dependencies, named) = try await makeFixture(accountName: "Beispielkarte")
        let other = Account(name: "Haushalt", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([other])
        let capture = CaptureWalletPayment(dependencies: dependencies)

        try await capture.assign(cardTitle: "Beispielkarte", to: other.id)
        _ = try await capture.execute(walletInput())
        #expect(try await transactions(dependencies).map(\.accountID) == [other.id])

        try await capture.assign(cardTitle: "Beispielkarte", to: UUID())
        _ = try await capture.execute(walletInput(at: paidAt.addingTimeInterval(600)))
        #expect(try await Set(transactions(dependencies).map(\.accountID)) == [other.id, named.id])
    }

    @Test("Jeder Ausgang steht mit seinem Grund im Protokoll")
    func logsEveryOutcome() async throws {
        let (dependencies, account) = try await makeFixture()
        let capture = CaptureWalletPayment(dependencies: dependencies)

        _ = try await capture.execute(walletInput(accountID: account.id))
        _ = try await capture.execute(walletInput(at: paidAt.addingTimeInterval(5), accountID: account.id))
        _ = try await capture.execute(walletInput(body: "Zahlung über 5,00 € abgelehnt", at: paidAt.addingTimeInterval(10), accountID: account.id))
        await #expect(throws: RecordWalletPaymentError.self) {
            try await capture.execute(walletInput(body: "kein Betrag", at: paidAt.addingTimeInterval(20), accountID: account.id))
        }
        await #expect(throws: RecordWalletPaymentError.accountNotFound) {
            try await capture.execute(walletInput(at: paidAt.addingTimeInterval(30), accountID: UUID()))
        }
        await #expect(throws: RecordWalletPaymentError.accountAmbiguous) {
            try await capture.execute(walletInput(card: " ", at: paidAt.addingTimeInterval(40)))
        }

        let statuses = try await dependencies.walletCaptureStore.entries().reversed().map(\.status)
        #expect(statuses == [.recorded, .duplicate, .ignored, .invalidAmount, .accountNotFound, .missingCard])
        #expect(try await transactions(dependencies).count == 1)
    }

    @Test("Datei übersteht einen Neustart, begrenzt das Protokoll und meldet eine defekte Datei, ohne die Buchung zu verhindern")
    func filePersistence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-\(UUID().uuidString)/captures.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let accountID = UUID()
        let store = LocalWalletCaptureStore(fileURL: url)
        for index in 0..<(LocalWalletCaptureStore.maxEntries + 3) {
            try await store.save(WalletCaptureEntry(
                id: UUID(), receivedAt: paidAt.addingTimeInterval(Double(index)), cardTitle: "K", merchant: "\(index)",
                amountText: nil, notificationText: nil, status: .recorded, accountName: nil
            ))
        }
        try await store.setLink(cardTitle: "K", accountID: accountID)

        let reopened = LocalWalletCaptureStore(fileURL: url)
        #expect(try await reopened.entries().count == LocalWalletCaptureStore.maxEntries)
        #expect(try await reopened.entries().first?.merchant == "202")
        try await reopened.clearEntries()
        #expect(try await reopened.links().map(\.accountID) == [accountID])

        try Data("defekt".utf8).write(to: url)
        let broken = LocalWalletCaptureStore(fileURL: url)
        await #expect(throws: (any Error).self) { try await broken.entries() }
        #expect(try Data(contentsOf: url) == Data("defekt".utf8))

        let (dependencies, account) = try await makeFixture()
        let base = CaptureWalletPayment(dependencies: dependencies)
        _ = try await CaptureWalletPayment(recorder: base.recorder, store: broken).execute(walletInput(accountID: account.id))
        #expect(try await transactions(dependencies).count == 1)

        try await broken.deleteAll()
        #expect(try await broken.entries().isEmpty)
    }

    @Test("Einstellungsseite: offene Karten zuerst, Zuordnen bucht nach, Leeren behält die Zuordnung")
    @MainActor
    func settingsModel() async throws {
        let (dependencies, account) = try await makeFixture()
        let capture = CaptureWalletPayment(dependencies: dependencies)
        let model = WalletCaptureModel(dependencies: dependencies)
        await model.load()
        #expect(ScreenState(load: model.loadState, hasContent: model.hasContent) == .empty)

        _ = try await capture.execute(walletInput(card: "Reisekonto"))
        _ = try await capture.execute(walletInput(card: "Zebra", at: paidAt.addingTimeInterval(600)))
        await model.load()
        #expect(model.cards.map(\.title) == ["Zebra", "Reisekonto"])
        #expect(model.cards.map(\.accountID) == [nil, account.id])

        let revision = dependencies.changeTracker.revision
        await model.assign(model.cards[0], to: account.id)
        #expect(model.actionError == nil)
        #expect(model.entries.allSatisfy { !$0.needsAttention })
        #expect(dependencies.changeTracker.revision > revision)

        await model.clearEntries()
        #expect(model.entries.isEmpty)
        #expect(model.cards.map(\.title) == ["Zebra"])

        try await LocalDataResetService(dependencies: dependencies).wipe()
        await model.load()
        #expect(!model.hasContent)
    }
}
