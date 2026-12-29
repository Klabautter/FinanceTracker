import Foundation
import Testing

@testable import FinanceTracker

/// Demo-Modus: erfundene Daten zeigen, die eigenen weder zeigen noch ändern.
@MainActor
@Suite("DemoMode")
struct DemoModeTests {
    private struct Boom: Error {}

    private func makeBootstrapper(
        own: AppDependencies,
        defaults: UserDefaults?,
        demoFactory: @escaping @Sendable () throws -> AppDependencies = { try DemoMode.makeDependencies(baseCurrency: .eur) }
    ) -> AppBootstrapper {
        AppBootstrapper(factory: { own }, demoFactory: demoFactory, demoDefaults: defaults)
    }

    private func ownData() async throws -> AppDependencies {
        let own = try AppDependencies.inMemory()
        try await own.accountRepository.upsert([Account(name: "Eigenes Konto", type: .checking, currency: .eur, source: .manual)])
        return own
    }

    @Test("Einschalten zeigt die Demo, Ausschalten wieder dieselben eigenen Daten")
    func switchesBackAndForth() async throws {
        let own = try await ownData()
        let defaults = UserDefaults.temporary()
        let bootstrapper = makeBootstrapper(own: own, defaults: defaults)
        _ = try await bootstrapper.readyDependencies()
        #expect(bootstrapper.demoSwitch?.isOn == false)

        await bootstrapper.setDemoMode(true)
        let shown = try await bootstrapper.shownDependencies()
        let names = try await shown.accountRepository.accounts().map(\.name)
        #expect(!names.isEmpty)
        #expect(!names.contains("Eigenes Konto"))
        #expect(try await shown.transactionRepository.count() > 100)
        #expect(bootstrapper.demoSwitch?.isOn == true)
        // Kurzbefehle erfassen Zahlungen weiter in den eigenen Daten.
        #expect(try await bootstrapper.readyDependencies().changeTracker === own.changeTracker)

        await bootstrapper.setDemoMode(false)
        #expect(try await bootstrapper.shownDependencies().changeTracker === own.changeTracker)
        #expect(try await own.accountRepository.accounts().map(\.name) == ["Eigenes Konto"])
        #expect(!defaults.bool(forKey: DemoMode.defaultsKey))
    }

    @Test("Nach einem Neustart erscheinen die eigenen Daten auch nicht kurz")
    func staysOnAfterRelaunch() async throws {
        let own = try await ownData()
        let defaults = UserDefaults.temporary()
        defaults.set(true, forKey: DemoMode.defaultsKey)
        let bootstrapper = makeBootstrapper(own: own, defaults: defaults)
        guard case .loading = bootstrapper.shown else {
            Issue.record("Vor der Demo darf nichts anderes zu sehen sein")
            return
        }
        _ = try await bootstrapper.readyDependencies()
        #expect(try await bootstrapper.shownDependencies().changeTracker !== own.changeTracker)
    }

    @Test("Öffnet die Demo nicht, bleiben die eigenen Daten verdeckt, bis man sie beendet")
    func failureKeepsOwnDataHidden() async throws {
        let own = try await ownData()
        let bootstrapper = makeBootstrapper(own: own, defaults: .temporary(), demoFactory: { throw Boom() })
        _ = try await bootstrapper.readyDependencies()
        await bootstrapper.setDemoMode(true)
        guard case .failed = bootstrapper.shown else {
            Issue.record("Erwartet war der Fehler der Demo")
            return
        }
        await #expect(throws: AppBootstrapError.storageUnavailable) { _ = try await bootstrapper.shownDependencies() }
        await bootstrapper.setDemoMode(false)
        #expect(try await bootstrapper.shownDependencies().changeTracker === own.changeTracker)
    }

    @Test("Prüfläufe ohne Einstellungen haben keinen Demo-Modus")
    func unavailableWithoutDefaults() async throws {
        let own = try await ownData()
        let bootstrapper = makeBootstrapper(own: own, defaults: nil)
        #expect(bootstrapper.demoSwitch == nil)
        await bootstrapper.setDemoMode(true)
        #expect(bootstrapper.demo == nil)
    }

    @Test("Die Demo hat eigene Einstellungen, Belege und Schlüssel und erreicht keine iCloud")
    func demoIsSeparate() async throws {
        let demo = try DemoMode.makeDependencies(baseCurrency: .eur)
        let own = try AppDependencies.inMemory()
        #expect(demo.userDefaultsSuiteName != nil)
        #expect(demo.userDefaults != .standard)
        #expect(demo.attachmentsDirectory != nil)
        #expect(demo.attachmentsDirectory != own.attachmentsDirectory)
        #expect(demo.preferences.plannedSpending != nil)
        #expect(own.preferences.plannedSpending == nil)
        #expect(demo.enableBankingCredentialStore.readApplicationID() == nil)

        await demo.cloudSyncCoordinator.setEnabled(true, dependencies: demo)
        guard case .unavailable = demo.cloudSyncCoordinator.status else {
            Issue.record("iCloud-Sync der Demo: \(demo.cloudSyncCoordinator.status)")
            return
        }
    }

    @Test("Ein Beleg aus der Demo landet in ihrem Ordner und ist nach dem Ausschalten weg")
    func demoAttachmentsStayInTheDemo() async throws {
        let own = try await ownData()
        let bootstrapper = makeBootstrapper(own: own, defaults: .temporary())
        _ = try await bootstrapper.readyDependencies()
        await bootstrapper.setDemoMode(true)
        let demo = try await bootstrapper.shownDependencies()
        let transaction = try #require(try await demo.transactionRepository.transactions(matching: TransactionQuery()).first)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data("%PDF".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let model = TransactionAttachmentModel(transactionID: transaction.id, dependencies: demo)
        await model.importFile(source)
        let attachment = try #require(model.attachments.first)
        let directory = try #require(demo.attachmentsDirectory)
        let file = directory.appendingPathComponent(attachment.localRelativePath)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: try #require(own.attachmentsDirectory).appendingPathComponent(attachment.localRelativePath).path))

        await bootstrapper.setDemoMode(false)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Pausierte Hinweise werden zurückgezogen und danach neu geplant")
    func suspendedNotificationsComeBack() async throws {
        let own = try AppDependencies.inMemory()
        let now = Date()
        own.userDefaults.set(true, forKey: LocalNotificationRefresher.enabledKey)
        own.userDefaults.set(
            ["zugestellt": now.addingTimeInterval(-60), "geplant": now.addingTimeInterval(86_400)],
            forKey: LocalNotificationRefresher.deliveredKey
        )
        let service = SettingsNotificationsTests.MockNotificationService(granted: true)
        await LocalNotificationRefresher(dependencies: own, service: service).suspend(now: now)
        #expect(await service.scheduledBatches.last?.isEmpty == true)
        let remembered = own.userDefaults.dictionary(forKey: LocalNotificationRefresher.deliveredKey)
        #expect(remembered?.keys.sorted() == ["zugestellt"])
    }
}
