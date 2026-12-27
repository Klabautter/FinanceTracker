import Foundation
import Testing

@testable import FinanceTracker

/// Zustandsmaschine für iCloud: Zwei Geräte legen an, ändern, löschen und
/// machen rückgängig, in zufälliger Folge und mit Abgleichen dazwischen.
/// Danach müssen beide denselben Stand haben, kein Abgleich darf scheitern,
/// und ein Backup muss auf jedem Gerät jederzeit möglich sein.
///
/// Schlägt ein Lauf fehl, stehen Startwert und Schritte in der Meldung.
@MainActor
@Suite("CloudSyncStateMachine")
struct CloudSyncStateMachineTests {
    @MainActor
    private final class Device {
        enum UndoStep {
            case edit(TransactionEditChange)
            case deletion(TransactionBundle)
        }

        let name: String
        let dependencies: AppDependencies
        let engine: CloudSyncEngine
        let attachments: URL
        var undo: [UndoStep] = []

        init(name: String, relay: InMemoryCloudRelay, keyStore: InMemorySyncKeyStore) throws {
            self.name = name
            attachments = FileManager.default.temporaryDirectory
                .appendingPathComponent("ft-sync-model-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
            dependencies = try AppDependencies.inMemory()
            let stateStore = SyncStateStore.inMemory()
            engine = CloudSyncEngine(
                dependencies: dependencies,
                stateStore: stateStore,
                keyStore: keyStore,
                transport: RelayDeviceTransport(relay: relay, stateStore: stateStore),
                attachmentsDirectoryURL: attachments
            )
        }

        /// Alles, was auf beiden Geräten gleich sein muss, als Text.
        func contents() async throws -> [String] {
            let backup = try await BackupService.makeBackup(dependencies: dependencies)
            func ids(_ ids: [UUID]?) -> String { (ids ?? []).map(\.uuidString).sorted().joined(separator: ",") }
            return (
                backup.transactions.map { "Buchung \($0.id) \($0.amount.amount) \(String(describing: $0.categoryID))" }
                    + backup.categories.map { "Kategorie \($0.id) \($0.name) \(String(describing: $0.parentID))" }
                    + backup.tags.map { "Tag \($0.id) \($0.name)" }
                    + backup.annotations.map { "Notiz \($0.transactionID) \($0.note ?? "-") \(ids($0.tagIDs))" }
                    + backup.splitLines.map { "Teil \($0.parentTransactionID) \($0.amount) \(String(describing: $0.categoryID))" }
                    + backup.rules.map { "Regel \($0.id) \($0.categoryID)" }
            ).sorted()
        }
    }

    @Test("Zufällige Abläufe auf zwei Geräten enden im selben Stand", arguments: 1 ... 40)
    func devicesConverge(seed: Int) async throws {
        var random = SeededRandom(seed: UInt64(seed))
        var log: [String] = []
        let relay = InMemoryCloudRelay()
        let keyStore = InMemorySyncKeyStore()
        let devices = [
            try Device(name: "Mac", relay: relay, keyStore: keyStore),
            try Device(name: "iPhone", relay: relay, keyStore: keyStore)
        ]
        defer { devices.forEach { try? FileManager.default.removeItem(at: $0.attachments) } }

        let account = Account(id: random.uuid(), name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await devices[0].dependencies.accountRepository.upsert([account])

        func step(_ text: String, on device: Device) { log.append("\(device.name): \(text)") }
        var context: Comment { "Startwert \(seed): \(log.joined(separator: " → "))" }

        func sync(_ device: Device) async throws {
            step("Abgleich", on: device)
            do {
                _ = try await device.engine.synchronize()
            } catch {
                Issue.record(error, context)
                throw error
            }
        }
        for device in devices { try await sync(device) }

        for number in 0 ..< 40 {
            let device = devices.randomElement(using: &random)!
            let dependencies = device.dependencies
            let categories = try await dependencies.categoryRepository.categories().sorted { $0.id.uuidString < $1.id.uuidString }
            let transactions = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
                .sorted { $0.id.uuidString < $1.id.uuidString }
            let tags = try await dependencies.tagRepository.tags().sorted { $0.id.uuidString < $1.id.uuidString }

            switch Int.random(in: 0 ..< 100, using: &random) {
            case 0 ..< 12:
                let parent = random.chance(50) ? categories.filter { $0.parentID == nil }.randomElement(using: &random) : nil
                try await dependencies.categoryRepository.upsert([FinanceTracker.Category(
                    id: random.uuid(), name: "K\(number)", systemIconName: "tag", parentID: parent?.id
                )])
                step("Kategorie K\(number)\(parent.map { " unter \($0.name)" } ?? "")", on: device)
            case 12 ..< 25:
                try await dependencies.transactionRepository.upsert([Transaction(
                    id: random.uuid(), accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                    amount: Money(amount: Decimal(-10 - number), currency: .eur), bookedAt: Date(),
                    rawDescription: "Kauf \(number)", categoryID: categories.randomElement(using: &random)?.id
                )])
                step("Kauf \(number)", on: device)
            case 25 ..< 30:
                try await dependencies.tagRepository.upsert([Tag(id: random.uuid(), name: "T\(number)")])
                step("Tag T\(number)", on: device)
            case 30 ..< 50:
                guard let row = transactions.randomElement(using: &random) else { continue }
                let category = categories.randomElement(using: &random)?.id
                let tag = tags.randomElement(using: &random)?.id
                var change = TransactionEditChange()
                if random.chance(50) {
                    try await change.write([row.id], category: { _ in category }, using: dependencies)
                } else {
                    try await change.write([row.id], annotation: {
                        $0.note = "N\(number)"
                        $0.tagIDs = tag.map { [$0] }
                    }, using: dependencies)
                }
                if !change.isEmpty { device.undo.append(.edit(change)) }
                step("ändert \(row.rawDescription ?? "")", on: device)
            case 50 ..< 55:
                guard let row = transactions.randomElement(using: &random) else { continue }
                try await dependencies.transactionSplitRepository.replaceAll(parentTransactionID: row.id, with: [
                    TransactionSplitLine(id: random.uuid(), parentTransactionID: row.id, amount: 4,
                                         categoryID: categories.randomElement(using: &random)?.id),
                    TransactionSplitLine(id: random.uuid(), parentTransactionID: row.id, amount: abs(row.amount.amount) - 4)
                ])
                step("teilt \(row.rawDescription ?? "") auf", on: device)
            case 55 ..< 62:
                guard let row = transactions.randomElement(using: &random) else { continue }
                device.undo.append(.deletion(try await dependencies.transactionRepository.bundle(ids: [row.id])))
                try await dependencies.transactionRepository.deleteTransactions(ids: [row.id])
                step("löscht \(row.rawDescription ?? "")", on: device)
            case 62 ..< 70:
                // Erst die Unterkategorien, dann die Hauptkategorie, wie in der App.
                guard let category = categories.randomElement(using: &random) else { continue }
                for doomed in categories.filter({ $0.parentID == category.id }) + [category] {
                    try await dependencies.categoryRepository.delete(id: doomed.id, reassignTo: nil)
                }
                step("löscht \(category.name) samt Unterkategorien", on: device)
            case 70 ..< 73:
                guard let tag = tags.randomElement(using: &random) else { continue }
                try await dependencies.tagRepository.delete(id: tag.id)
                step("löscht \(tag.name)", on: device)
            case 73 ..< 82:
                switch device.undo.popLast() {
                case .edit(let change): try await change.revert(using: dependencies)
                case .deletion(let bundle): _ = try await dependencies.transactionRepository.restore(bundle)
                case nil: continue
                }
                step("⌘Z", on: device)
            default:
                try await sync(device)
            }
            do {
                _ = try await BackupService.makeBackup(dependencies: dependencies)
            } catch {
                Issue.record(error, context)
                return
            }
        }

        // Ausschwingen lassen, dann muss Ruhe sein.
        for _ in 0 ..< 3 { for device in devices { try await sync(device) } }
        let mac = try await devices[0].contents()
        let iphone = try await devices[1].contents()
        #expect(
            mac == iphone,
            "nur Mac: \(Set(mac).subtracting(iphone).sorted()), nur iPhone: \(Set(iphone).subtracting(mac).sorted()) – \(context.rawValue)"
        )
        for device in devices {
            let summary = try await device.engine.synchronize()
            #expect(summary.uploaded == 0 && summary.downloaded == 0 && summary.deletedLocally == 0, context)
        }
    }
}
