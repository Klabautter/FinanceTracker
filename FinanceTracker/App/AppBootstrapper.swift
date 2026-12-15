import Foundation
import os
import SwiftUI

/// Fehler beim Öffnen der lokalen Datenbank (z. B. für App Intents).
enum AppBootstrapError: Error {
    case storageUnavailable
}

/// Simulierter Storage-Fehler für den Launch State `-ui-testing-error-storage`.
enum AppBootstrapSimulatedError: Error {
    case simulatedStorageFailure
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

    private(set) var state: State = .loading

    private let factory: @Sendable () throws -> AppDependencies
    private var openTask: Task<Void, Never>?

    init(factory: @escaping @Sendable () throws -> AppDependencies = {
        if AppLaunchEnvironment.live.isUITestingStorageErrorMode {
            throw AppBootstrapSimulatedError.simulatedStorageFailure
        }
        return try AppDependencies.live()
    }) {
        self.factory = factory
        start()
    }

    /// Wartet, bis die Datenbank offen ist (für Kurzbefehle, die vor dem
    /// Fenster ankommen). Versucht bei einem früheren Hintergrundfehler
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
                self.state = .failed(String(localized: "Versuche es erneut. Hilft das nicht, beende die App und öffne sie neu."))
            }
        }
    }
}

struct StorageRecoveryView: View {
    let message: String
    let retryAction: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Lokale Daten konnten nicht geöffnet werden", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text("\(message)\n\nFinanceTracker hat keine Daten gelöscht oder verändert.")
        } actions: {
            Button("Erneut versuchen", action: retryAction)
                .primaryActionStyle()
                .controlSize(.large)
        }
        // Dieselbe Arbeitsfläche wie die übrige App statt Weiß.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas.ignoresSafeArea())
    }
}
