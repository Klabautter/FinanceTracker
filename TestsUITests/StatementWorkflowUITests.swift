import XCTest
#if os(macOS)
import AppKit
#endif

/// Nur die isolierte Screenshot-Demo liefert gezielt zwei fehlgeschlagene
/// Zeilen. Der Test liest weder ein echtes Konto noch die persönliche Ablage.
@MainActor
final class StatementWorkflowUITests: XCTestCase {
    func testHiddenChartAndImportNavigation() {
        continueAfterFailure = false
        #if os(macOS)
        guard !NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == UITestLaunch.bundleID && $0.bundleURL?.path.hasPrefix("/Applications/") == true
        }) else {
            XCTFail("Die installierte App läuft. Der Test würde sie beenden.")
            return
        }
        #endif

        #if os(macOS)
        let app = UITestLaunch.application()
        #else
        let app = XCUIApplication()
        #endif
        app.launchArguments = ["-screenshot-demo", "-ui-testing-privacy-on", "-ApplePersistenceIgnoreState", "YES"]
        UITestLaunch.launchAndAwaitWindow(app)
        defer { app.terminate() }
        app.activate()

        func select(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 8))
            #if os(macOS)
            app.activate()
            element.click()
            #else
            element.tap()
            #endif
        }

        let chart = app.descendants(matching: .any)["home-pace-chart"].firstMatch
        XCTAssertTrue(chart.waitForExistence(timeout: 10))
        XCTAssertEqual(chart.value as? String, "Beträge verborgen")
        // Swift Charts legte früher trotz maskierter Zusammenfassung eigene
        // Bereiche (z. B. „0 bis 5“ mit konkreten Beträgen) im Baum an.
        let segments = NSPredicate(format: "label MATCHES %@", "^[0-9]+ bis [0-9]+$")
        XCTAssertEqual(app.descendants(matching: .any).matching(segments).count, 0)
        #if os(iOS)
        XCTAssertTrue(app.buttons["Alle Kategorien anzeigen"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Alle Transaktionen"].firstMatch.exists)
        // Beide Wege stehen direkt unter der Kurve und sind groß genug.
        for identifier in ["dashboard-import-issues", "dashboard-review-queue"] {
            let link = app.buttons[identifier].firstMatch
            XCTAssertTrue(link.exists)
            XCTAssertGreaterThanOrEqual(link.frame.height.rounded(), 44)
            XCTAssertGreaterThan(link.frame.minY, chart.frame.maxY)
        }
        // Eine bloße Hochrechnung steht beim Budget, nicht als Hinweis.
        let forecast = NSPredicate(format: "identifier == 'home-alert' AND label CONTAINS 'bei diesem Tempo'")
        XCTAssertEqual(app.buttons.matching(forecast).count, 0)
        #else
        XCTAssertTrue(app.buttons["dashboard-review-queue"].firstMatch.exists)
        XCTAssertTrue(app.buttons["dashboard-liquidity-total"].firstMatch.exists)
        #endif

        select(app.buttons["dashboard-import-issues"].firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["import-batch-issues-sheet"].firstMatch.waitForExistence(timeout: 6))
        for index in [3, 5] {
            let prefix = "Zeile \(index)"
            let issue = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
            XCTAssertTrue(app.staticTexts.matching(issue).firstMatch.waitForExistence(timeout: 3))
        }
        select(app.buttons["Fertig"].firstMatch)
        // Beide Übersichten bieten den Import jetzt direkt an. Der bisherige
        // Weg über die Konten bleibt ebenfalls erreichbar.
        let dashboardAdd = app.buttons["dashboard-add-data"].firstMatch
        select(dashboardAdd)
        select(app.buttons["data-source-file"].firstMatch)
        XCTAssertTrue(app.buttons["import-choose-file"].firstMatch.waitForExistence(timeout: 6))
        select(app.buttons["import-close"].firstMatch)
        XCTAssertTrue(dashboardAdd.waitForExistence(timeout: 6))
        #if os(iOS)
        select(app.buttons["Alle Konten"].firstMatch)
        #else
        select(app.descendants(matching: .any)["sidebar-Konten & Verbindungen"].firstMatch)
        #endif
        let addSource = app.buttons["account-add-source-button"].firstMatch
        select(addSource)
        select(app.buttons["data-source-file"].firstMatch)
        XCTAssertTrue(app.buttons["import-choose-file"].firstMatch.waitForExistence(timeout: 6))
        select(app.buttons["import-close"].firstMatch)
        XCTAssertTrue(addSource.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["import-choose-file"].firstMatch.exists)
    }
}
