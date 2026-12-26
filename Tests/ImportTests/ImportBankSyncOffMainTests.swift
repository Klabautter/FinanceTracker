import Foundation
import Synchronization
import Testing

@testable import FinanceTracker

/// Merkt sich je Schritt, ob er auf dem Main-Thread lief.
private final class MainThreadLog: Sendable {
    private let entries = Mutex<[String: Bool]>([:])

    nonisolated func record(_ step: String) {
        let onMain = Thread.isMainThread
        entries.withLock { $0[step] = onMain }
    }

    var ranOnMain: [String: Bool] { entries.withLock { $0 } }
}

private struct ProbeImportProvider: ImportProvider {
    let identifier = "probe_thread_csv"
    let displayName = "Thread-Probe"
    let transactionSource: TransactionSource = .genericCSV
    let log = MainThreadLog()

    func canHandle(_ file: ImportFile) async throws -> Bool {
        log.record("canHandle")
        return true
    }

    func parse(_ file: ImportFile) async throws -> ProviderParseResult {
        log.record("parse")
        return ProviderParseResult(
            totalRows: 1,
            transactions: [
                ImportedTransaction(
                    externalID: "probe-1",
                    amount: Money(amount: Decimal(string: "-9.99")!, currency: .eur),
                    bookedAt: Date(timeIntervalSince1970: 1_786_000_000),
                    rawDescription: "Probe",
                    rawMerchantName: "Probe",
                    merchantDisplayName: "Probe"
                )
            ],
            issues: []
        )
    }
}

private struct ProbeBankProvider: BankDataProviderStub {
    let identifier = "probe_bank"
    let displayName = "Probe Bank"
    let log = MainThreadLog()

    func connectionStatus(connectionID: String) async throws -> RemoteConnectionState {
        RemoteConnectionState(linkedAccountIDs: ["acc-probe"], authorization: .ready)
    }

    func fetchAccountData(accountID: String, dateFrom: Date?) async throws -> RemoteBankAccountData {
        log.record("fetch")
        let day = Calendar.gmt.date(from: DateComponents(year: 2026, month: 8, day: 20))
        return RemoteBankAccountData(
            account: RemoteBankAccount(
                id: "acc-probe", providerAccountID: "acc-probe", ownerName: "Probe Nutzer",
                maskedIBAN: "•••• 1111", currency: .eur
            ),
            transactions: [("probe-T1", Decimal(string: "-12.50")!), ("probe-T2", Decimal(100))].map { (id: String, amount: Decimal) in
                RemoteBankTransaction(
                    externalID: id, state: .booked, amount: Money(amount: amount, currency: .eur),
                    bookingDate: day, valueDate: day, creditorName: "PROBE MARKT", debtorName: nil,
                    remittanceInformation: "Probe \(id)"
                )
            }
        )
    }
}

/// AGENTS #24: Parsen und Bankabruf halten die Oberfläche nicht an.
@MainActor
@Suite("Import und Bankabruf im Hintergrund")
struct ImportBankSyncOffMainTests {
    @Test("prepareFile erkennt und parst abseits des Main-Threads")
    func prepareRunsInBackground() async throws {
        let provider = ProbeImportProvider()
        let store = try SwiftDataStore(inMemory: true)
        let dependencies = AppDependencies.make(
            container: store.container, baseCurrency: .eur, importProviders: [provider]
        )
        try await dependencies.accountRepository.upsert([
            Account(name: "Probe-Konto", type: .checking, currency: .eur, source: .csvImport)
        ])
        let model = ImportModel(dependencies: dependencies)
        await model.loadAccounts()
        try #require(model.selectedAccountID != nil)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).csv")
        try "Date,Memo,Amount\n2026-08-05,Probe,-9.99\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        await model.prepareFile(at: url)

        guard case .reviewing = model.phase else {
            Issue.record("Expected reviewing, got \(model.phase)")
            return
        }
        #expect(provider.log.ranOnMain == ["canHandle": false, "parse": false])
    }

    @Test("sync ruft die Bank abseits des Main-Threads ab")
    func syncRunsInBackground() async throws {
        let dependencies = try AppDependencies.inMemory()
        let provider = ProbeBankProvider()
        let service = BankSyncService(dependencies: dependencies, provider: provider)
        let connection = try await service.connect(
            institution: BankInstitution(id: "PROBE", name: "Probe"),
            providerConnectionID: "probe-req-1"
        )

        let result = try await service.sync(connection: connection)

        #expect(result.accountsSynced == 1)
        #expect(result.importedCount == 2)
        #expect(provider.log.ranOnMain == ["fetch": false])
        #expect(try await dependencies.transactionRepository.count() == 2)
    }
}
