import Foundation

@testable import FinanceTracker

extension AppDependencies {
    /// Leere Datenbank im Arbeitsspeicher, Basiswährung Euro.
    static func inMemory() throws -> AppDependencies {
        try inMemoryWithStore().1
    }

    static func inMemoryWithStore() throws -> (SwiftDataStore, AppDependencies) {
        let store = try SwiftDataStore(inMemory: true)
        return (store, .make(container: store.container, baseCurrency: .eur))
    }

    /// Dieselben Abhängigkeiten, nur mit den genannten Repositories ausgetauscht.
    func replacing(
        transactions: (any TransactionRepository)? = nil,
        annotations: (any TransactionAnnotationRepository)? = nil,
        accounts: (any AccountRepository)? = nil,
        categories: (any CategoryRepository)? = nil,
        rules: (any CategoryRuleRepository)? = nil,
        importBatches: (any ImportBatchRepository)? = nil,
        splits: (any TransactionSplitRepository)? = nil,
        connections: (any ConnectionRepository)? = nil,
        commitments: (any RecurringCommitmentRepository)? = nil
    ) -> AppDependencies {
        AppDependencies(
            transactionRepository: transactions ?? transactionRepository,
            transactionAnnotationRepository: annotations ?? transactionAnnotationRepository,
            transactionCollectionRepository: transactionCollectionRepository,
            transactionCollectionOverrideRepository: transactionCollectionOverrideRepository,
            accountRepository: accounts ?? accountRepository,
            categoryRepository: categories ?? categoryRepository,
            merchantRepository: merchantRepository,
            ruleRepository: rules ?? ruleRepository,
            importBatchRepository: importBatches ?? importBatchRepository,
            connectionRepository: connections ?? connectionRepository,
            budgetRepository: budgetRepository,
            tagRepository: tagRepository,
            transactionSplitRepository: splits ?? transactionSplitRepository,
            sharedExpenseShareRepository: sharedExpenseShareRepository,
            recurringCommitmentRepository: commitments ?? recurringCommitmentRepository,
            transactionAttachmentRepository: transactionAttachmentRepository,
            bankProviderFactory: bankProviderFactory,
            importProviders: importProviders,
            changeTracker: changeTracker,
            baseCurrency: baseCurrency,
            notificationScheduler: notificationScheduler,
            fxRateProvider: fxRateProvider,
            backupRestoreService: backupRestoreService,
            preferences: preferences,
            userDefaultsSuiteName: userDefaultsSuiteName,
            attachmentsDirectory: attachmentsDirectory
        )
    }
}

extension UserDefaults {
    /// Leere Einstellungen für einen Test, abgelegt im Ordner des Testlaufs.
    static func temporary() -> UserDefaults {
        UserDefaults(suiteName: AppDataDirectory.unitTestSettingsSuite()!)!
    }
}

/// Drei Ausbaustufen, weil fehlende Repositories das Verhalten ändern.
extension ImportPipeline {
    static func transactionsOnly(
        _ dependencies: AppDependencies, providers: [any ImportProvider]? = nil
    ) -> ImportPipeline {
        ImportPipeline(
            providers: providers ?? dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository
        )
    }

    static func withRulesAndBatches(_ dependencies: AppDependencies) -> ImportPipeline {
        ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository
        )
    }

    static func complete(_ dependencies: AppDependencies) -> ImportPipeline {
        ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository,
            categoryRepository: dependencies.categoryRepository,
            accountRepository: dependencies.accountRepository
        )
    }
}

extension Calendar {
    static let berlin = gregorian(TimeZone(identifier: "Europe/Berlin")!)
    static let vienna = gregorian(TimeZone(identifier: "Europe/Vienna")!)
    static let gmt = gregorian(.gmt)

    private static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

private final class BundleMarker {}

/// Datei aus `Tests/Fixtures`.
func fixtureData(_ name: String, ext: String = "csv") throws -> Data {
    guard let url = Bundle(for: BundleMarker.self).url(forResource: name, withExtension: ext) else {
        throw ImportError.parsingFailed(stage: "testSetup", reason: "Fixture \(name).\(ext) nicht gefunden.")
    }
    return try Data(contentsOf: url)
}

/// Swift-Zeilen unter einem Projektordner, auf die das Muster passt, als
/// „Datei:Zeile“. Für Tests, die den Quelltext selbst prüfen.
func sourceLines(in folder: String, matching pattern: String) throws -> [String] {
    let regex = try NSRegularExpression(pattern: pattern)
    let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(folder, isDirectory: true)
    let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }
        .filter { $0.pathExtension == "swift" } ?? []
    var hits: [String] = []
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        for (index, line) in text.components(separatedBy: .newlines).enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if regex.firstMatch(in: line, range: range) != nil {
                hits.append("\(file.lastPathComponent):\(index + 1)")
            }
        }
    }
    return hits
}
