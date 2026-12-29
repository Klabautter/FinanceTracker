import AppIntents
import SwiftUI

#if os(macOS)
/// Die sandboxed Release-App zeigt unter macOS 26 beim Start über
/// LaunchServices kein SwiftUI-Fenster. Der Delegat aktiviert die App und
/// holt das erste Fenster nach vorn, bewusst in allen Konfigurationen, auch
/// wenn Debug (ohne Sandbox) es ohnehin zeigt.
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
        NSApp.activate(ignoringOtherApps: true)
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
    /// Dateien, die aufs Dock-Symbol gezogen oder mit der App geöffnet werden.
    @State private var importFileInbox = ImportFileInbox()
    @State private var privacyState = PrivacyPresentationState(
        forcedHidesAmounts: AppLaunchEnvironment.live.forcedPrivacyHidesAmounts
    )
    /// Eigener Schalter für die Demo: Wer dort Beträge ein- oder ausblendet,
    /// ändert die eigene Einstellung nicht.
    @State private var demoPrivacyState = PrivacyPresentationState(
        defaults: UserDefaults(suiteName: DemoMode.settingsSuite) ?? .standard, forcedHidesAmounts: false
    )
    private var shownPrivacyState: PrivacyPresentationState {
        bootstrapper.demo == nil ? privacyState : demoPrivacyState
    }

    init() {
        let bootstrapper = AppBootstrapper()
        _bootstrapper = State(initialValue: bootstrapper)
        // Kurzbefehle (App Intents) bekommen dieselben Abhängigkeiten wie die
        // App, sobald die Datenbank offen ist.
        AppDependencyManager.shared.add { try await bootstrapper.readyDependencies() }
        AppDependencyManager.shared.add(key: ShownData.dependencyKey) { try await bootstrapper.shownDependencies() }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch bootstrapper.shown {
                case .loading:
                    LoadingStateView(label: String(localized: "Öffne lokale Datenbank …"), showsLabel: true)
                        // Dieselbe Arbeitsfläche wie danach, kein Weiß-Blitz.
                        .background(AppPalette.canvas.ignoresSafeArea())

                case .ready(let dependencies):
                    RunningAppView(dependencies: dependencies, isDemo: bootstrapper.demo != nil)
                        // Andere Daten: Auswahl, Modelle und Aufgaben neu.
                        .id(ObjectIdentifier(dependencies.changeTracker))

                case .failed(let message):
                    StorageRecoveryView(message: message) {
                        bootstrapper.start()
                    }
                    .task {
                        if let smokeTest = AppSmokeTest.current {
                            smokeTest.recordOpenFailure()
                            smokeTest.quit()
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
            .environment(shownPrivacyState)
            .environment(\.demoMode, bootstrapper.demoSwitch)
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
                .environment(shownPrivacyState)
                .environment(\.demoMode, bootstrapper.demoSwitch)
        }
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var settingsContent: some View {
        if case .ready(let dependencies) = bootstrapper.shown {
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
