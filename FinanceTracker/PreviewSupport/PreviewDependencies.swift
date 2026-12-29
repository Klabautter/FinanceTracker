#if DEBUG
import Foundation
import SwiftData

@MainActor
enum PreviewDependencies {
    static func dependencies() -> AppDependencies {
        guard let store = try? SwiftDataStore(inMemory: true) else {
            fatalError("Preview store could not be created")
        }
        let dependencies = AppDependencies.make(container: store.container, baseCurrency: .eur)
        seedDemoData(into: store.container)
        return dependencies
    }

    /// Erfundene Demo-Daten für Previews und den Screenshot-Modus
    /// (`-screenshot-demo`, immer in einem isolierten Store).
    nonisolated static func seedDemoData(into container: ModelContainer) {
        do {
            try DemoDataFactory.insert(into: container)
        } catch {
            preconditionFailure("Demo data could not be inserted: \(error)")
        }
    }
}
#endif
