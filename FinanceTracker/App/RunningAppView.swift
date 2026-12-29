import SwiftUI

/// Die geöffnete App samt allem, was nebenher läuft: Startschritte, Bankabruf,
/// iCloud, Widgets und Hinweise. Gehört zu genau einem Datensatz; wechselt er
/// (Demo-Modus), enden diese Aufgaben mit der View.
struct RunningAppView: View {
    let dependencies: AppDependencies
    let isDemo: Bool
    @Environment(PrivacyPresentationState.self) private var privacyState
    /// Katalog und Migrationen des Starts sind durch.
    @State private var startupFinished = false
    /// Ein neuer Kalendertag schreibt Widget und Hinweise neu.
    @State private var today = Calendar.current.startOfDay(for: Date())

    /// Bank, iCloud und Hinweise gibt es nur für die eigenen Daten.
    private var reachesOutside: Bool { AppLaunchEnvironment.isRegularLaunch && !isDemo }

    var body: some View {
        RootView(dependencies: dependencies)
            .task { await start() }
            .onChange(of: dependencies.changeTracker.localRevision) {
                guard startupFinished, reachesOutside else { return }
                dependencies.cloudSyncCoordinator.handleLocalChange(dependencies: dependencies)
            }
            // Widgets (Roadmap 10.4) und Hinweise: Stand nach jeder Änderung,
            // an jedem neuen Tag und bei Umschalten des Privatsphäre-Modus neu schreiben.
            // Test- und Rauchtest-Läufe schreiben nichts. Im Demo-Modus zeigen
            // auch die Widgets die Demo.
            .task(id: WidgetRefreshKey(
                revision: dependencies.changeTracker.revision,
                hidesAmounts: privacyState.hidesAmounts,
                day: today
            )) {
                guard AppLaunchEnvironment.isRegularLaunch else { return }
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await WidgetSnapshotPublisher.publish(
                    dependencies: dependencies,
                    hidesAmounts: privacyState.hidesAmounts
                )
                // Erst nach den Migrationen des Starts: Doppelte Buchungen
                // davor könnten ein Budget scheinbar überschreiten.
                guard startupFinished, reachesOutside else { return }
                try? await LocalNotificationRefresher(dependencies: dependencies).refresh()
            }
            .onCalendarDayChange { today = $0 }
            .onReceive(NotificationCenter.default.publisher(for: Self.didBecomeActiveNotification)) { _ in
                // Zurück in der App: sofort prüfen, statt auf die
                // nächste Zeitprüfung zu warten.
                guard startupFinished, reachesOutside else { return }
                Task {
                    await dependencies.cloudSyncCoordinator.syncWithBanks(
                        trigger: .automatic,
                        dependencies: dependencies
                    )
                }
            }
            .environment(\.syncCloudBeforeRefresh, CloudRefreshAction {
                guard reachesOutside else { return }
                await dependencies.cloudSyncCoordinator.syncNow(dependencies: dependencies)
            })
            .environment(\.syncBanksBeforeRefresh, CloudRefreshAction {
                guard reachesOutside else { return }
                await dependencies.cloudSyncCoordinator.syncWithBanks(
                    trigger: .manual,
                    dependencies: dependencies
                )
            })
    }

    private func start() async {
        // MacUX-Automatisierung: System-Katalog (Standardkategorien +
        // Händler-Regeln) für JEDE Installation, inkl. einmaligem Rückfill
        // offener Buchungen.
        await SystemCatalogSeeder(dependencies: dependencies).seedIfNeeded()
        // Reste früherer Import-Rückgängig-Läufe entfernen,
        // sonst ließen sich Backups nicht wiederherstellen.
        _ = try? await dependencies.transactionRepository.purgeOrphanedDependents()
        // Doppelte Buchungen zusammenführen (Enable Banking).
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
            smokeTest.quit()
            return
        }
        if reachesOutside {
            await dependencies.cloudSyncCoordinator.startIfEnabled(dependencies: dependencies)
        }
        await runAutomaticBankSync()
    }

    /// Verbundene Banken von selbst abrufen: gleich nach dem Start und
    /// danach, solange die App läuft, sobald der letzte Abruf alt genug ist
    /// (`BankSyncPolicy`). Erst nach Katalog und Migrationen, damit neue
    /// Umsätze sofort richtig eingeordnet werden.
    private func runAutomaticBankSync() async {
        startupFinished = true
        guard reachesOutside else { return }
        while !Task.isCancelled {
            await dependencies.bankSyncCoordinator.syncAll(trigger: .automatic, dependencies: dependencies)
            // Auch ohne neue Daten: Ein neuer Tag kann einen Hinweis auslösen.
            try? await LocalNotificationRefresher(dependencies: dependencies).refresh()
            try? await Task.sleep(for: .seconds(30 * 60))
        }
    }

    private static var didBecomeActiveNotification: Notification.Name {
        #if os(macOS)
        NSApplication.didBecomeActiveNotification
        #else
        UIApplication.didBecomeActiveNotification
        #endif
    }
}

/// Auslöser für das Neuschreiben des Widget-Stands.
private struct WidgetRefreshKey: Equatable {
    let revision: Int
    let hidesAmounts: Bool
    let day: Date
}
