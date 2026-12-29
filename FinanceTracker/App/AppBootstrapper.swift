import Foundation
import os
import SwiftUI

/// Fehler beim Öffnen der lokalen Datenbank (z. B. für App Intents).
enum AppBootstrapError: Error {
    case storageUnavailable
}

@MainActor
@Observable
final class AppBootstrapper {
    private static let logger = Logger(subsystem: "de.klabautter.FinanceTracker", category: "storage")

    enum State {
        case loading
        case ready(AppDependencies)
        case failed(String)
    }

    /// Die eigenen Daten; im Demo-Modus laufen sie unsichtbar weiter.
    private(set) var state: State = .loading
    /// Die erfundenen Daten, `nil` außerhalb des Demo-Modus.
    private(set) var demo: State?
    private(set) var isSwitchingDemo = false
    /// Was Fenster, Widgets und Auskünfte zeigen.
    var shown: State { demo ?? state }

    private let factory: @Sendable () throws -> AppDependencies
    private let demoFactory: @Sendable () throws -> AppDependencies
    /// Merkt den Demo-Modus über den Neustart; `nil` in Prüfläufen, dort gibt
    /// es ihn nicht.
    private let demoDefaults: UserDefaults?
    private var openTask: Task<Void, Never>?

    init(
        factory: @escaping @Sendable () throws -> AppDependencies = {
            if AppLaunchEnvironment.live.isUITestingStorageErrorMode {
                throw AppBootstrapError.storageUnavailable
            }
            return try AppDependencies.live()
        },
        demoFactory: @escaping @Sendable () throws -> AppDependencies = {
            try DemoMode.makeDependencies(baseCurrency: AppDependencies.storedBaseCurrency(in: .standard))
        },
        demoDefaults: UserDefaults? = AppLaunchEnvironment.isRegularLaunch ? .standard : nil
    ) {
        self.factory = factory
        self.demoFactory = demoFactory
        self.demoDefaults = demoDefaults
        // Vor allem anderen: Die eigenen Daten dürfen auch beim Start nicht
        // kurz aufblitzen.
        if demoDefaults?.bool(forKey: DemoMode.defaultsKey) == true {
            demo = .loading
            Task { await openDemo() }
        }
        start()
    }

    // MARK: - Demo-Modus

    /// Schalter für die Einstellungen; `nil`, wo es keinen Demo-Modus gibt.
    var demoSwitch: DemoModeSwitch? {
        guard demoDefaults != nil else { return nil }
        return DemoModeSwitch(isOn: demo != nil, isSwitching: isSwitchingDemo) { [weak self] in
            await self?.setDemoMode($0)
        }
    }

    func setDemoMode(_ isOn: Bool) async {
        guard let demoDefaults, !isSwitchingDemo, isOn != (demo != nil) else { return }
        demoDefaults.set(isOn, forKey: DemoMode.defaultsKey)
        guard isOn else {
            demo = nil
            DemoMode.removeFiles()
            return
        }
        await openDemo()
        // Eingeplante Hinweise nennen echte Beträge und Zahlungen.
        if case .ready(let dependencies) = state {
            await LocalNotificationRefresher(dependencies: dependencies).suspend()
        }
    }

    private func openDemo() async {
        isSwitchingDemo = true
        defer { isSwitchingDemo = false }
        let demoFactory = demoFactory
        let result = await Task.detached(priority: .userInitiated) { Result { try demoFactory() } }.value
        switch result {
        case .success(let dependencies):
            demo = .ready(dependencies)
        case .failure(let error):
            Self.logger.error("Demo konnte nicht geöffnet werden: \(String(reflecting: error), privacy: .private)")
            demo = .failed(String(localized: "Die Demo konnte nicht geöffnet werden. Deine Daten sind unverändert."))
        }
    }

    // MARK: - Eigene Daten

    /// Wartet auf die eigenen Daten, auch im Demo-Modus: Kurzbefehle erfassen
    /// Zahlungen weiter dort. Kommen sie vor dem Fenster an, öffnet die
    /// Datenbank noch. Versucht bei einem früheren Hintergrundfehler
    /// (z. B. vor dem ersten Entsperren) genau einmal erneut zu öffnen,
    /// statt dauerhaft auf `.failed` stehen zu bleiben.
    func readyDependencies() async throws -> AppDependencies {
        var didRetry = false
        while true {
            switch state {
            case .ready(let dependencies):
                return dependencies
            case .failed:
                guard !didRetry else {
                    throw AppBootstrapError.storageUnavailable
                }
                didRetry = true
                start()
                try await Task.sleep(for: .milliseconds(50))
            case .loading:
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Wartet auf die Daten, die die App gerade zeigt.
    func shownDependencies() async throws -> AppDependencies {
        while let demo {
            switch demo {
            case .ready(let dependencies): return dependencies
            case .failed: throw AppBootstrapError.storageUnavailable
            case .loading: try await Task.sleep(for: .milliseconds(50))
            }
        }
        return try await readyDependencies()
    }

    /// Öffnet die Datenbank (inklusive Migration) im Hintergrund: Eine
    /// große oder zu migrierende Datenbank blockiert so nicht das Fenster,
    /// und der Ladezustand ist tatsächlich zu sehen (Rule 24).
    func start() {
        state = .loading
        openTask?.cancel()
        let factory = factory
        openTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try factory() }
            }.value
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let dependencies):
                self.state = .ready(dependencies)
            case .failure(let error):
                Self.logger.error("Lokale Datenbank konnte nicht geöffnet werden: \(String(reflecting: error), privacy: .private)")
                // Die Überschrift nennt das Problem schon; hier steht, was hilft.
                self.state = .failed(String(localized: "Daten konnten nicht geöffnet werden. Es wurde nichts gelöscht oder verändert. Hilft ein neuer Versuch nicht, öffne die App neu."))
            }
        }
    }
}

struct StorageRecoveryView: View {
    let message: String
    let retryAction: () -> Void
    @Environment(\.demoMode) private var demoMode

    var body: some View {
        Group {
            if let demoMode, demoMode.isOn {
                ErrorStateView(message: message, retryTitle: String(localized: "Demo-Modus beenden")) {
                    Task { await demoMode.setOn(false) }
                }
            } else {
                ErrorStateView(message: message, retryAction: retryAction)
            }
        }
        // Dieselbe Arbeitsfläche wie die übrige App statt Weiß.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas.ignoresSafeArea())
    }
}
