import Foundation
import Testing

@testable import FinanceTracker

/// Tests hinterlassen nichts in den Einstellungen des Macs.
@Suite("TestIsolationGuard")
struct TestIsolationGuardTests {
    @Test("Testeinstellungen kommen aus UserDefaults.temporary(), nicht aus einem benannten Bereich")
    func noNamedSettings() throws {
        let hits = try sourceLines(in: "Tests", matching: #"UserDefaults\(suiteName:|SuiteName:\s*""#)
            .filter { !$0.hasPrefix("TestHelpers.swift:") }
        #expect(hits.isEmpty, "Legt Dateien in ~/Library/Preferences an: \(hits.joined(separator: ", "))")
    }

    @Test("Testeinstellungen sind leer, voneinander getrennt und liegen im Ordner des Testlaufs")
    func temporarySettings() throws {
        let root = try #require(AppDataDirectory.unitTestRoot()).path
        let suite = try #require(AppDataDirectory.unitTestSettingsSuite())
        #expect(suite.hasPrefix(root + "/"))
        #expect(AppDataDirectory.unitTestSettingsSuite() != suite)

        let first = UserDefaults.temporary()
        first.set(true, forKey: "isolation")
        #expect(first.bool(forKey: "isolation"))
        #expect(UserDefaults.temporary().object(forKey: "isolation") == nil)
        #expect(UserDefaults.standard.object(forKey: "isolation") == nil)
    }
}
