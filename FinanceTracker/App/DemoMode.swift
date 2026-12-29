import Foundation
import SwiftUI

/// Demo-Modus: Die App zeigt erfundene Finanzen, damit man sie anderen zeigen
/// kann. Die Demo hat alles für sich (Datenbank im Speicher, Einstellungen,
/// Belegordner, Schlüssel) und erreicht weder Bank noch iCloud. Die eigenen
/// Daten bleiben daneben unverändert, Kurzbefehle erfassen Zahlungen weiter dort.
enum DemoMode {
    static let defaultsKey = "demoModeEnabled"

    /// Einstellungen der Demo; Unit-Tests bekommen einen eigenen Bereich.
    static let settingsSuite = "de.klabautter.FinanceTracker.demo"

    private static var filesDirectory: URL {
        (AppDataDirectory.unitTestRoot() ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("FinanceTrackerDemo", isDirectory: true)
    }

    /// Jede Demo beginnt frisch: nichts von der letzten bleibt übrig.
    static func makeDependencies(baseCurrency: CurrencyCode) throws -> AppDependencies {
        removeFiles()
        let suite = AppDataDirectory.unitTestSettingsSuite() ?? settingsSuite
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let store = try SwiftDataStore(inMemory: true)
        try DemoDataFactory.insert(into: store.container)
        let dependencies = AppDependencies.make(
            container: store.container,
            baseCurrency: baseCurrency,
            fxRateProvider: ECBFXRateProvider(loadsHistory: AppDataDirectory.unitTestRoot() == nil),
            userDefaultsSuiteName: suite,
            categoryAdvisor: MerchantCategoryAdvisorFactory.systemAdvisor(),
            questionInterpreter: FinanceQuestionInterpreterFactory.systemInterpreter(),
            walletCaptureStore: LocalWalletCaptureStore(),
            attachmentsDirectory: filesDirectory.appendingPathComponent("Attachments", isDirectory: true)
        )
        // Mit Betrag zeigt der Plan auch, was noch frei ist.
        dependencies.preferences.setPlannedSpending(Money(amount: 2_400, currency: .eur))
        return dependencies
    }

    static func removeFiles() {
        try? FileManager.default.removeItem(at: filesDirectory)
    }
}

/// Schalter des Demo-Modus für die Views. Fehlt in Vorschauen, Tests und
/// Prüfläufen; dort gibt es nichts umzuschalten.
struct DemoModeSwitch {
    let isOn: Bool
    let isSwitching: Bool
    let setOn: @MainActor (Bool) async -> Void
}

extension EnvironmentValues {
    @Entry var demoMode: DemoModeSwitch?
}
