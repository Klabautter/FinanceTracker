import AppIntents
import SwiftUI
import os

#if os(macOS)
/// WP24 (§188, Release-Rehearsal-Befund): Die sandboxed Release-App
/// präsentiert unter macOS 26 (26.6.1) bei Launch über LaunchServices
/// kein SwiftUI-Fenster, reproduziert via A/B (Debug unsandboxed: 1
/// Fenster; Release sandboxed: 0 Fenster, auch über Finder-open). Der
/// Delegat aktiviert die App und order-front das erste Fenster explizit.
/// DEBUG präsentiert ohnehin (unsandboxed Entitlements);
/// der Fix läuft bewusst in ALLEN Konfigurationen.
@MainActor
final class WindowPresentationAppDelegate: NSObject, NSApplicationDelegate {
    // Der Host von Unit-Tests braucht kein Fenster und darf beim Start
    // keiner anderen App den Fokus entziehen. UI-Tests bleiben interaktiv.
    static var isUnitTestHost: Bool {
        AppDataDirectory.unitTestRoot() != nil && !AppLaunchEnvironment.live.hasAnyUITestingFlag
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if Self.isUnitTestHost { NSApp.setActivationPolicy(.prohibited) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isUnitTestHost else { return }
        presentMainWindowIfNeeded()
        // Zweiter Anlauf, falls die SwiftUI-Szene das Fenster erst nach dem
        // Delegat-Callback erzeugt.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.presentMainWindowIfNeeded()
        }
    }

    private func presentMainWindowIfNeeded() {
        let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "WindowPresentation")
        NSApp.activate(ignoringOtherApps: true)
        var visibleCount = 0
        var canBecomeMainCount = 0
        for window in NSApp.windows {
            if window.isVisible { visibleCount += 1 }
            if window.canBecomeMain { canBecomeMainCount += 1 }
        }
        logger.notice("WindowPresentation check: \(NSApp.windows.count, privacy: .public) windows, visible=\(visibleCount, privacy: .public), canBecomeMain=\(canBecomeMainCount, privacy: .public)")
        #if DEBUG
        if let size = AppLaunchEnvironment.live.visualQAWindowSize,
           let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
            window.setContentSize(size)
        }
        #endif
        let hasVisibleMainWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        guard !hasVisibleMainWindow else { return }
        for window in NSApp.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
            break
        }
    }
}
#endif

extension Scene {
    @SceneBuilder
    var financeWindowConfiguration: some Scene {
        #if os(macOS)
        self
            .defaultSize(
                width: Self.visualQAWindowSize.width,
                height: Self.visualQAWindowSize.height
            )
            .windowResizability(.contentMinSize)
        #else
        self
        #endif
    }

    #if os(macOS)
    private static var visualQAWindowSize: CGSize {
        #if DEBUG
        if let size = AppLaunchEnvironment.live.visualQAWindowSize { return size }
        #endif
        return CGSize(width: 1240, height: 800)
    }
    #endif
}

@main
struct FinanceTrackerApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(WindowPresentationAppDelegate.self) private var appDelegate
    @State private var updateChecker = UpdateChecker()
    /// ⌘Z in Sheets mit gemeinsamem Verlauf, unabhängig vom Fokus.
    @State private var sheetUndoRouting = SheetUndoRouting()
    #endif
    @State private var bootstrapper: AppBootstrapper
    /// Katalog und Migrationen des Starts sind durch.
    @State private var startupFinished = false
    /// Dateien, die aufs Dock-Symbol gezogen oder mit der App geöffnet werden.
    @State private var importFileInbox = ImportFileInbox()
    @State private var privacyState = PrivacyPresentationState(
        forcedHidesAmounts: AppLaunchEnvironment.live.forcedPrivacyHidesAmounts
    )
    init() {
        let bootstrapper = AppBootstrapper()
        _bootstrapper = State(initialValue: bootstrapper)
        // Kurzbefehle (App Intents) bekommen dieselben Abhängigkeiten wie die
        // App, sobald die Datenbank offen ist.
        AppDependencyManager.shared.add { try await bootstrapper.readyDependencies() }
    }

    /// Beendet die App nach dem Rauchtest (`-smoke-test`).
    private static func quitAfterSmokeTest() {
        #if os(macOS)
        NSApplication.shared.terminate(nil)
        #else
        exit(0)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch bootstrapper.state {
                case .loading:
                    LoadingStateView(label: String(localized: "Öffne lokale Datenbank …"), showsLabel: true)
                        // Dieselbe Arbeitsfläche wie danach, kein Weiß-Blitz.
                        .background(AppPalette.canvas.ignoresSafeArea())

                case .ready(let dependencies):
                    RootView(dependencies: dependencies)
                        .task {
                            // MacUX-Automatisierung: System-Katalog (Standard-
                            // kategorien + Händler-Regeln) für JEDER Installation,
                            // inkl. einmaligem Rückfill offener Buchungen.
                            await SystemCatalogSeeder(dependencies: dependencies).seedIfNeeded()
                            // Reste früherer Import-Rückgängig-Läufe entfernen,
                            // sonst ließen sich Backups nicht wiederherstellen.
                            _ = try? await dependencies.transactionRepository.purgeOrphanedDependents()
                            // Doppelte nach Neu-Autorisierung zusammenführen (Enable Banking).
                            _ = try? await EnableBankingExternalIDMigration(
                                transactionRepository: dependencies.transactionRepository
                            ).run()
                            // Fixkosten eines gelöschten Kontos aufs verbleibende umhängen.
                            _ = try? await RelinkOrphanedCommitments(
                                commitmentRepository: dependencies.recurringCommitmentRepository,
                                accountRepository: dependencies.accountRepository,
                                transactionRepository: dependencies.transactionRepository
                            ).run()
                            #if DEBUG
                            if AppLaunchEnvironment.live.showsSampleBankSyncNotice {
                                dependencies.bankSyncCoordinator.presentSampleSummaryForScreenshots()
                            }
                            if AppLaunchEnvironment.live.simulatesBankSync {
                                dependencies.bankSyncCoordinator.simulateSyncForScreenshots()
                            }
                            #endif
                            if let smokeTest = AppSmokeTest.current {
                                await smokeTest.recordOpened(dependencies)
                                smokeTest.removeIsolatedStore()
                                Self.quitAfterSmokeTest()
                                return
                            }
                            if Self.allowsAutomaticBankSync {
                                await dependencies.cloudSyncCoordinator.startIfEnabled(dependencies: dependencies)
                            }
                            await runAutomaticBankSync(dependencies)
                        }
                        .onChange(of: dependencies.changeTracker.revision) { _, revision in
                            guard startupFinished, Self.allowsAutomaticBankSync else { return }
                            dependencies.cloudSyncCoordinator.handleLocalChange(
                                revision: revision,
                                dependencies: dependencies
                            )
                        }
                        // Widgets (Roadmap 10.4): Stand nach jeder Änderung und
                        // bei Umschalten des Privatsphäre-Modus neu schreiben.
                        // Test-, Demo- und Rauchtest-Läufe schreiben nichts.
                        .task(id: WidgetRefreshKey(
                            revision: dependencies.changeTracker.revision,
                            hidesAmounts: privacyState.hidesAmounts
                        )) {
                            guard Self.allowsAutomaticBankSync else { return }
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled else { return }
                            await WidgetSnapshotPublisher.publish(
                                dependencies: dependencies,
                                hidesAmounts: privacyState.hidesAmounts
                            )
                        }
                        .onReceive(NotificationCenter.default.publisher(for: Self.didBecomeActiveNotification)) { _ in
                            // Zurück in der App: sofort prüfen, statt auf die
                            // nächste Zeitprüfung zu warten.
                            guard startupFinished, Self.allowsAutomaticBankSync else { return }
                            Task {
                                await dependencies.cloudSyncCoordinator.syncWithBanks(
                                    trigger: .automatic,
                                    dependencies: dependencies
                                )
                            }
                        }
                        .environment(\.syncCloudBeforeRefresh, CloudRefreshAction {
                            guard Self.allowsAutomaticBankSync else { return }
                            await dependencies.cloudSyncCoordinator.syncIfEnabled(dependencies: dependencies)
                        })
                        .environment(\.syncBanksBeforeRefresh, CloudRefreshAction {
                            guard Self.allowsAutomaticBankSync else { return }
                            await dependencies.cloudSyncCoordinator.syncWithBanks(
                                trigger: .manual,
                                dependencies: dependencies
                            )
                        })

                case .failed(let message):
                    StorageRecoveryView(message: message) {
                        bootstrapper.start()
                    }
                    .task {
                        if let smokeTest = AppSmokeTest.current {
                            smokeTest.recordOpenFailure()
                            smokeTest.removeIsolatedStore()
                            Self.quitAfterSmokeTest()
                        }
                    }
                }
            }
            #if os(macOS)
            // Gewähltes Erscheinungsbild setzen, sobald NSApp verfügbar ist
            // (in DEBUG hat die QA-Vorgabe `-ui-testing-appearance` Vorrang).
            .task {
                #if DEBUG
                applyVisualQAAppearance()
                #else
                AppearancePreference.stored().apply()
                #endif
            }
            #endif
            .environment(privacyState)
            .environment(importFileInbox)
            // Eine Datei (Dock-Symbol, „Öffnen mit") geht in den Import; der
            // Rücksprung der Bank-Anmeldung (financetracker://bank-callback)
            // an den offenen Verbindungsdialog.
            .onOpenURL { url in
                if url.isFileURL {
                    importFileInbox.offer(url)
                } else {
                    NotificationCenter.default.post(name: .financeTrackerOpenURL, object: url)
                }
            }
            #if os(macOS)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .environment(sheetUndoRouting)
            #endif
        }
        .financeWindowConfiguration
        #if os(macOS)
        // Direkt gestartete App und XCUITest präsentieren wie bisher ein Fenster.
        .defaultLaunchBehavior(WindowPresentationAppDelegate.isUnitTestHost ? .suppressed : .presented)
        .commands {
            FinanceCommands(updateChecker: updateChecker, sheetUndoRouting: sheetUndoRouting)
        }
        #endif

        #if os(macOS)
        Settings {
            settingsContent
                .environment(privacyState)
        }
        #endif
    }

    /// Verbundene Banken von selbst abrufen: gleich nach dem Start und
    /// danach, solange die App läuft, sobald der letzte Abruf alt genug ist
    /// (`BankSyncPolicy`). Erst nach Katalog und Migrationen, damit neue
    /// Umsätze sofort richtig eingeordnet werden.
    private func runAutomaticBankSync(_ dependencies: AppDependencies) async {
        startupFinished = true
        guard Self.allowsAutomaticBankSync else { return }
        while !Task.isCancelled {
            await dependencies.bankSyncCoordinator.syncAll(trigger: .automatic, dependencies: dependencies)
            await scheduleConsentReminders(dependencies)
            try? await Task.sleep(for: .seconds(30 * 60))
        }
    }

    /// Erinnerungen vor dem Ablauf eines Bankzugangs als terminierte
    /// Mitteilungen; macOS stellt sie auch zu, wenn die App nicht läuft.
    /// Nur mit eingeschalteten Hinweisen, ohne andere Hinweise zu wiederholen.
    private func scheduleConsentReminders(_ dependencies: AppDependencies) async {
        guard UserDefaults.standard.bool(forKey: SettingsModel.notificationsEnabledKey),
              let connections = try? await dependencies.connectionRepository.connections() else { return }
        let reminders = dependencies.notificationScheduler.consentReminders(for: connections)
        await LocalNotificationService().replaceConsentReminders(reminders)
    }

    /// Test- und Demo-Läufe bleiben lesend.
    private static var allowsAutomaticBankSync: Bool {
        AppLaunchEnvironment.live.allowsAutomaticBankSync && AppDataDirectory.unitTestRoot() == nil
    }

    private static var didBecomeActiveNotification: Notification.Name {
        #if os(macOS)
        NSApplication.didBecomeActiveNotification
        #else
        UIApplication.didBecomeActiveNotification
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var settingsContent: some View {
        if case .ready(let dependencies) = bootstrapper.state {
            // P1 UX: NavigationStack, damit der Datenquellen-Link auf
            // Konten & Verbindungen auch im Settings-Fenster funktioniert.
            NavigationStack {
                SettingsView(
                    dependencies: dependencies,
                    updatesContent: AnyView(UpdateSettingsSection(updateChecker: updateChecker))
                )
            }
            .frame(width: 620, height: 500)
            .scrollIndicators(.never)
        } else {
            Text("Lokale Daten nicht verfügbar.")
                .frame(width: 420, height: 240)
        }
    }
    #endif

    #if DEBUG
    #if os(macOS)
    /// WP36: Zuverlässige QA-Appearance via NSApp (wirkt auf Fenster-Chrome
    /// UND Content). Achtung Fallstrick: preferredColorScheme/colorScheme am
    /// Window-Root hängt die macOS-26-Fenster-Präsentation auf; niemals
    /// dorthin zurückbauen.
    private func applyVisualQAAppearance() {
        guard let appearance = AppLaunchEnvironment.live.visualQAAppearance else {
            AppearancePreference.stored().apply()
            return
        }
        NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    }
    #endif
    #endif

}

extension Notification.Name {
    /// Von außen geöffnete App-Adresse (z. B. Rücksprung der Bank-Anmeldung).
    static let financeTrackerOpenURL = Notification.Name("de.klabautter.FinanceTracker.openURL")
}

/// Auslöser für das Neuschreiben des Widget-Stands.
private struct WidgetRefreshKey: Equatable {
    let revision: Int
    let hidesAmounts: Bool
}
