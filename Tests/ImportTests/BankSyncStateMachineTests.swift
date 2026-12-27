import Foundation
import Testing

@testable import FinanceTracker

/// Zustandsmaschine für den Bankabruf: Eine gespielte Bank würfelt Käufe,
/// Vormerkungen, Buchungen, Stornos und Tage, die App ruft zwischendurch ab.
/// Nach jedem Abruf muss in der App genau das zählen, was die Bank führt.
///
/// Schlägt ein Lauf fehl, stehen Startwert und Schritte in der Meldung.
@MainActor
@Suite("BankSyncStateMachine")
struct BankSyncStateMachineTests {
    /// Wie die Bank ihre Umsätze kennzeichnet.
    enum IDStyle: String, CaseIterable, Sendable {
        /// Dieselbe Kennung vorgemerkt und gebucht.
        case stable
        /// Beim Buchen eine neue Kennung.
        case changesOnBooking
        /// Erst die Buchung hat eine Kennung.
        case onlyBooked
        case none
    }

    private struct Bank {
        struct Item {
            let number: Int
            var isPending: Bool
            var cents: Int
            let day: Int
            var bookedDay: Int?
            let merchant: String
        }

        let ids: IDStyle
        var today = 0
        var items: [Item] = []
        private var lastNumber = 0

        init(ids: IDStyle) { self.ids = ids }

        mutating func buy(cents: Int, merchant: String, pending: Bool) {
            lastNumber += 1
            items.append(Item(
                number: lastNumber, isPending: pending, cents: cents, day: today,
                bookedDay: pending ? nil : today, merchant: merchant
            ))
        }

        func externalID(of item: Item) -> String? {
            switch ids {
            case .stable: "T-\(item.number)"
            case .changesOnBooking: item.isPending ? "P-\(item.number)" : "B-\(item.number)"
            case .onlyBooked: item.isPending ? nil : "B-\(item.number)"
            case .none: nil
            }
        }
    }

    private enum ResponseOrder: CaseIterable { case newestFirst, oldestFirst, shuffled }

    private static let firstDay = Calendar.current.date(
        byAdding: .day, value: -70, to: Calendar.current.startOfDay(for: Date())
    )!

    private static func date(_ day: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: day, to: firstDay)!
    }

    @Test("Zufällige Abläufe: Die App zählt genau, was die Bank führt", arguments: IDStyle.allCases, 1 ... 10)
    func appMatchesBank(ids: IDStyle, seed: Int) async throws {
        var random = SeededRandom(seed: UInt64(seed))
        var bank = Bank(ids: ids)
        var log: [String] = []

        let dependencies = try AppDependencies.inMemory()
        let provider = MockBankDataProvider()
        let service = BankSyncService(dependencies: dependencies, provider: provider)
        let connectionID = try await service.connect(
            institution: provider.stubbedInstitutions[0], providerConnectionID: "model"
        ).id

        func sync() async throws {
            var connection = try #require(try await dependencies.connectionRepository.connection(id: connectionID))
            let start = try await BankSyncService.fetchStart(for: connection, historyStart: nil, dependencies: dependencies)
            let order = ResponseOrder.allCases.randomElement(using: &random)!
            var rows = bank.items.filter { item in start.map { Self.date(item.bookedDay ?? item.day) >= $0 } ?? true }
            switch order {
            case .newestFirst: rows.reverse()
            case .oldestFirst: break
            case .shuffled: rows.shuffle(using: &random)
            }
            provider.stubbedTransactions = rows.map { item in
                RemoteBankTransaction(
                    externalID: bank.externalID(of: item),
                    state: item.isPending ? .pending : .booked,
                    amount: Money(amount: Decimal(-item.cents) / 100, currency: .eur),
                    bookingDate: item.bookedDay.map(Self.date),
                    valueDate: Self.date(item.day),
                    creditorName: item.merchant,
                    debtorName: nil,
                    remittanceInformation: "\(item.merchant) Kartenzahlung"
                )
            }
            log.append("Abruf \(order), \(rows.count) Zeilen")
            _ = try await service.sync(connection: connection)

            // Der Abruf war am gespielten Tag, nicht heute.
            connection = try #require(try await dependencies.connectionRepository.connection(id: connectionID))
            connection.lastSuccessfulSyncAt = Self.date(bank.today)
            try await dependencies.connectionRepository.upsert([connection])

            let counted = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
                .filter(\.status.isEffective)
            let app = counted.map { "\($0.amount.amount) \($0.status)" }.sorted()
            let expected = bank.items.map {
                "\(Decimal(-$0.cents) / 100) \($0.isPending ? TransactionStatus.pending : .booked)"
            }.sorted()
            try #require(app == expected, "Startwert \(seed), \(ids): \(log.joined(separator: " → "))")
        }

        for _ in 0 ..< 45 {
            switch Int.random(in: 0 ..< 100, using: &random) {
            case 0 ..< 30:
                // Wenige Beträge und Händler: gleiche Käufe am selben Tag sind häufig.
                let cents = [450, 450, 1200].randomElement(using: &random)!
                let merchant = ["BAECKEREI NORD", "KAFFEE ECKE"].randomElement(using: &random)!
                let pending = random.chance(50)
                bank.buy(cents: cents, merchant: merchant, pending: pending)
                log.append("\(pending ? "Vormerkung" : "Kauf") \(cents) \(merchant)")
            case 30 ..< 50:
                guard let index = bank.items.indices.filter({ bank.items[$0].isPending }).randomElement(using: &random) else { continue }
                bank.items[index].isPending = false
                bank.items[index].bookedDay = bank.today
                // Tankstelle, Hotel: gebucht wird ein anderer Betrag.
                if random.chance(25) { bank.items[index].cents += 130 }
                log.append("Buchung #\(bank.items[index].number) \(bank.items[index].cents)")
            case 50 ..< 54:
                // Die Bank ändert den Betrag, solange er vorgemerkt ist.
                guard let index = bank.items.indices.filter({ bank.items[$0].isPending }).randomElement(using: &random) else { continue }
                bank.items[index].cents += 210
                log.append("Vormerkung #\(bank.items[index].number) jetzt \(bank.items[index].cents)")
            case 54 ..< 59:
                guard let index = bank.items.indices.filter({ bank.items[$0].isPending }).randomElement(using: &random) else { continue }
                log.append("Storno #\(bank.items.remove(at: index).number)")
            case 59 ..< 77:
                let days = Int.random(in: 1 ... 4, using: &random)
                guard bank.today + days < 70 else { continue }
                bank.today += days
                log.append("+\(days) Tage")
            default:
                try await sync()
            }
        }
        try await sync()
        // Ein zweiter Abruf ohne Neuigkeiten ändert nichts.
        try await sync()
    }
}
