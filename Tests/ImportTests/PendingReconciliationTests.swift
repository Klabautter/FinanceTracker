import Foundation
import Testing

@testable import FinanceTracker

/// Vorgemerkte Bankumsätze (AGENTS #21: Reconciliation, nicht bloß
/// Deduplizierung). Eine Vormerkung, die die Bank später mit anderem Betrag
/// bucht oder nie bucht, darf weder ewig vorgemerkt bleiben noch doppelt
/// zählen.
@MainActor
@Suite("PendingReconciliation")
struct PendingReconciliationTests {
    private struct Setup {
        let dependencies: AppDependencies
        let provider: MockBankDataProvider
        let service: BankSyncService
        let connectionID: UUID
    }

    private func makeSetup() async throws -> Setup {
        let dependencies = try AppDependencies.inMemory()
        let provider = MockBankDataProvider()
        let service = BankSyncService(dependencies: dependencies, provider: provider)
        let connection = try await service.connect(
            institution: provider.stubbedInstitutions[0],
            providerConnectionID: "pending-1"
        )
        return Setup(dependencies: dependencies, provider: provider, service: service, connectionID: connection.id)
    }

    /// Abruf mit dem gespeicherten Stand der Verbindung: Ab dem zweiten Abruf
    /// fragt er nur noch „seit dem letzten Abruf minus sieben Tage" ab.
    @discardableResult
    private func sync(_ setup: Setup, _ transactions: [RemoteBankTransaction]) async throws -> BankSyncResult {
        setup.provider.stubbedTransactions = transactions
        let connection = try #require(
            try await setup.dependencies.connectionRepository.connections().first { $0.id == setup.connectionID }
        )
        return try await setup.service.sync(connection: connection)
    }

    private func daysAgo(_ days: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -days, to: Calendar.current.startOfDay(for: Date()))!
    }

    private func remote(
        _ id: String?,
        _ amount: String,
        daysAgo days: Int,
        pending: Bool,
        merchant: String = "TANKSTELLE NORD"
    ) -> RemoteBankTransaction {
        RemoteBankTransaction(
            externalID: id,
            state: pending ? .pending : .booked,
            amount: Money(amount: Decimal(string: amount)!, currency: .eur),
            bookingDate: pending ? nil : daysAgo(days),
            valueDate: daysAgo(days),
            creditorName: merchant,
            debtorName: nil,
            remittanceInformation: "\(merchant) Kartenzahlung"
        )
    }

    private func stored(_ setup: Setup) async throws -> [Transaction] {
        try await setup.dependencies.transactionRepository.transactions(matching: TransactionQuery())
    }

    /// Was in Kontostand und Auswertungen zählt.
    private func countedTotal(_ transactions: [Transaction]) -> Decimal {
        transactions
            .filter { $0.status != .cancelled && $0.status != .reversed }
            .reduce(Decimal(0)) { $0 + $1.amount.amount }
    }

    @Test("Gleiche Bank-Kennung, gebucht mit anderem Betrag: dieselbe Zeile wird gebucht und übernimmt den Betrag")
    func bookedWithSameIDTakesBookedAmount() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [remote("AUTH-1", "-50.00", daysAgo: 3, pending: true)])
        let pendingRow = try #require(try await stored(setup).first)
        // Der Nutzer hat die Vormerkung schon eingeordnet.
        let categoryID = UUID()
        var categorized = pendingRow
        categorized.categoryID = categoryID
        try await setup.dependencies.transactionRepository.upsert([categorized])

        let result = try await sync(setup, [remote("AUTH-1", "-52.30", daysAgo: 1, pending: false)])

        let rows = try await stored(setup)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.id == pendingRow.id)
        #expect(row.status == .booked)
        #expect(row.amount == Money(amount: Decimal(string: "-52.30")!, currency: .eur))
        #expect(row.bookedAt == daysAgo(1))
        #expect(row.categoryID == categoryID)
        #expect(result.updatedCount == 1)
        #expect(result.importedCount == 0)
    }

    @Test("Ohne gemeinsame Kennung mit anderem Betrag gebucht: Vormerkung storniert, nichts zählt doppelt")
    func bookedWithOtherAmountDoesNotDoubleCount() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [remote(nil, "-50.00", daysAgo: 3, pending: true)])

        try await sync(setup, [remote("BOOK-7", "-52.30", daysAgo: 1, pending: false)])

        let rows = try await stored(setup)
        #expect(rows.count == 2)
        #expect(rows.first { $0.amount.amount == -50 }?.status == .cancelled)
        #expect(rows.first { $0.externalID == "BOOK-7" }?.status == .booked)
        #expect(countedTotal(rows) == Decimal(string: "-52.30")!)
    }

    @Test("Nie gebucht: Vormerkung, die die Bank nicht mehr meldet, wird storniert und bleibt nachvollziehbar")
    func droppedPendingIsCancelled() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [
            remote("AUTH-2", "-80.00", daysAgo: 2, pending: true, merchant: "HOTEL KAUTION"),
            remote("BOOK-1", "-12.00", daysAgo: 2, pending: false, merchant: "BAECKEREI")
        ])

        let result = try await sync(setup, [remote("BOOK-1", "-12.00", daysAgo: 2, pending: false, merchant: "BAECKEREI")])

        let rows = try await stored(setup)
        #expect(rows.count == 2)
        let hold = try #require(rows.first { $0.externalID == "AUTH-2" })
        #expect(hold.status == .cancelled)
        #expect(hold.amount.amount == -80)
        #expect(countedTotal(rows) == -12)
        #expect(result.updatedCount == 1)

        // Der Abruf steht im Importverlauf, mit dem Zustand davor (Undo).
        let batches = try await setup.dependencies.importBatchRepository.batches()
        let mutation = try #require(batches.flatMap(\.mutations).first {
            $0.transactionID == hold.id && $0.kind == .updated
        })
        #expect(mutation.previousSnapshot?.statusRaw == TransactionStatus.pending.rawValue)
    }

    @Test("Weiter gemeldete Vormerkung bleibt vorgemerkt")
    func stillReportedPendingStays() async throws {
        let setup = try await makeSetup()
        let pending = remote("AUTH-3", "-30.00", daysAgo: 1, pending: true)
        try await sync(setup, [pending])

        let result = try await sync(setup, [pending])

        let rows = try await stored(setup)
        #expect(rows.map(\.status) == [.pending])
        #expect(result.updatedCount == 0)
    }

    @Test("Vormerkung vor dem abgerufenen Zeitraum bleibt unangetastet")
    func pendingOutsideFetchedWindowStays() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [remote(nil, "-40.00", daysAgo: 120, pending: true)])

        // So weit zurück geben Banken nichts heraus: Über eine 120 Tage alte
        // Vormerkung sagt die Antwort nichts aus.
        try await sync(setup, [remote("BOOK-2", "-5.00", daysAgo: 1, pending: false, merchant: "KIOSK")])

        let rows = try await stored(setup)
        #expect(rows.first { $0.amount.amount == -40 }?.status == .pending)
    }

    @Test("Alte Vormerkung: Der Abruf reicht bis zu ihr zurück und storniert sie, sobald sie weg ist")
    func oldPendingIsStillChecked() async throws {
        let setup = try await makeSetup()
        let hold = remote("HOLD", "-250.00", daysAgo: 20, pending: true, merchant: "MIETWAGEN")
        try await sync(setup, [hold])

        try await sync(setup, [hold])
        #expect(try await stored(setup).map(\.status) == [.pending])
        let start = try #require(setup.provider.lastRequestedDateFrom ?? nil)
        #expect(start < daysAgo(20))

        try await sync(setup, [remote("FINAL", "-231.40", daysAgo: 1, pending: false, merchant: "MIETWAGEN")])
        #expect(countedTotal(try await stored(setup)) == Decimal(string: "-231.40")!)
        // Ohne offene Vormerkung gilt wieder der kurze Zeitraum.
        try await sync(setup, [])
        #expect(try #require(setup.provider.lastRequestedDateFrom ?? nil) > daysAgo(9))
    }

    @Test("Zwei gleiche Käufe am selben Tag zählen beide, auch wenn die Bank den neuen zuerst nennt")
    func identicalPurchasesNewestFirst() async throws {
        let setup = try await makeSetup()
        let first = remote("A", "-4.50", daysAgo: 1, pending: false)
        try await sync(setup, [first])
        try await sync(setup, [remote("B", "-4.50", daysAgo: 1, pending: false), first])

        #expect(try await stored(setup).map(\.externalID).compactMap { $0 }.sorted() == ["A", "B"])
    }

    @Test("Offene Vormerkung verschluckt keinen neuen, gleich teuren Kauf", arguments: [true, false])
    func openPendingDoesNotSwallowNewPurchase(newestFirst: Bool) async throws {
        let setup = try await makeSetup()
        let hold = remote("HOLD", "-4.50", daysAgo: 2, pending: true)
        let purchase = remote("NEU", "-4.50", daysAgo: 1, pending: false)
        try await sync(setup, [hold])
        try await sync(setup, newestFirst ? [purchase, hold] : [hold, purchase])

        #expect(Set(try await stored(setup).map(\.status)) == [.pending, .booked])
        #expect(countedTotal(try await stored(setup)) == -9)
    }

    @Test("Storniert und doch gebucht: dieselbe Zeile wird gebucht, Kategorie bleibt")
    func cancelledPendingIsRevivedByBooking() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [remote(nil, "-25.00", daysAgo: 3, pending: true)])
        let pendingRow = try #require(try await stored(setup).first)
        let categoryID = UUID()
        var categorized = pendingRow
        categorized.categoryID = categoryID
        try await setup.dependencies.transactionRepository.upsert([categorized])
        // Die Bank lässt die Vormerkung einen Abruf lang aus.
        try await sync(setup, [])
        #expect(try await stored(setup).first?.status == .cancelled)

        try await sync(setup, [remote("BOOK-3", "-25.00", daysAgo: 1, pending: false)])

        let rows = try await stored(setup)
        #expect(rows.count == 1)
        #expect(rows.first?.id == pendingRow.id)
        #expect(rows.first?.status == .booked)
        #expect(rows.first?.categoryID == categoryID)
    }

    @Test("Storniert und wieder als Vormerkung gemeldet: wieder vorgemerkt")
    func cancelledPendingReportedAgainIsPendingAgain() async throws {
        let setup = try await makeSetup()
        let pending = remote("AUTH-4", "-60.00", daysAgo: 2, pending: true)
        try await sync(setup, [pending])
        try await sync(setup, [])
        #expect(try await stored(setup).first?.status == .cancelled)

        try await sync(setup, [pending])

        let rows = try await stored(setup)
        #expect(rows.map(\.status) == [.pending])
    }

    @Test("Vormerkung per Datei gebucht: der nächste Bankabruf übernimmt sie statt sie doppelt anzulegen")
    func fileBooksPendingThenBankReports() async throws {
        let setup = try await makeSetup()
        try await sync(setup, [remote(nil, "-20.00", daysAgo: 3, pending: true)])
        let account = try #require(try await setup.dependencies.accountRepository.accounts().first)
        let day = daysAgo(2).formatted(.iso8601.year().month().day())
        let csv = "date,type,description,amount,currency\n\(day),card_spend,TANKSTELLE NORD,-20.00,EUR\n"
        let pipeline = ImportPipeline.withRulesAndBatches(setup.dependencies)
        _ = try await pipeline.run(ImportFile(fileName: nil, data: Data(csv.utf8)), into: account.id)
        #expect(try await setup.dependencies.transactionRepository.transactions(matching: TransactionQuery()).map(\.status) == [.booked])

        // Die Bank meldet sie erst noch als vorgemerkt, dann als gebucht.
        try await sync(setup, [remote(nil, "-20.00", daysAgo: 3, pending: true)])
        try await sync(setup, [remote("ref-1", "-20.00", daysAgo: 2, pending: false)])
        let rows = try await setup.dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(rows.map(\.source) == [.openBanking])
        #expect(rows.map(\.externalID) == ["ref-1"])
    }

    @Test("Ohne Angabe zum Zeitraum (kein Bankabruf) wird keine Vormerkung storniert")
    func pipelineWithoutWindowNeverCancels() async throws {
        let dependencies = try AppDependencies.inMemory()
        let pipeline = ImportPipeline.transactionsOnly(dependencies, providers: [])
        let accountID = UUID()
        func imported(_ amount: Decimal, pending: Bool, merchant: String) -> ImportedTransaction {
            ImportedTransaction(
                status: pending ? .pending : .booked,
                kind: .purchase,
                amount: Money(amount: amount, currency: .eur),
                bookedAt: pending ? nil : daysAgo(1),
                authorizedAt: pending ? daysAgo(2) : nil,
                rawDescription: merchant,
                rawMerchantName: merchant
            )
        }
        _ = try await pipeline.commitParsedTransactions(
            [imported(-50, pending: true, merchant: "HOTEL")],
            source: .openBanking, providerIdentifier: "test", into: accountID
        )
        _ = try await pipeline.commitParsedTransactions(
            [imported(-5, pending: false, merchant: "KIOSK")],
            source: .openBanking, providerIdentifier: "test", into: accountID
        )
        let rows = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        #expect(rows.first { $0.amount.amount == -50 }?.status == .pending)
    }

    @Test("Statuswechsel: vorgemerkt wird gebucht oder storniert, gebucht nie wieder vorgemerkt")
    func statusTransitions() {
        #expect(TransactionStatus.pending.canTransition(to: .booked))
        #expect(TransactionStatus.pending.canTransition(to: .cancelled))
        #expect(TransactionStatus.cancelled.canTransition(to: .booked))
        #expect(TransactionStatus.cancelled.canTransition(to: .pending))
        #expect(TransactionStatus.booked.canTransition(to: .reversed))
        #expect(TransactionStatus.booked.canTransition(to: .booked))
        #expect(!TransactionStatus.booked.canTransition(to: .pending))
        #expect(!TransactionStatus.booked.canTransition(to: .cancelled))
        #expect(!TransactionStatus.reversed.canTransition(to: .booked))
    }
}
