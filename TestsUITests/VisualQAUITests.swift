import XCTest
import AppKit

/// Visual-QA: Screenshots nur vom FinanceTracker-Fenster, in drei
/// Fenstergrößen, hell und dunkel, dazu Privacy ON als eigene Fälle.
/// Gewartet wird auf die Accessibility-Identifier `screen-ready-*`; sleep nur
/// als kurze Settling-Zeit danach.
///
/// Ausgabe: PNGs unter `TMP/FinanceTrackerVisualQA/` und zusätzlich als
/// xcresult-Attachments (keepAlways, Export via
/// `xcrun xcresulttool export attachments`).
final class VisualQAUITests: XCTestCase {

    // MARK: - Harness-Typen

    private struct QAVariant: Equatable {
        let windowSize: String
        let appearance: String
        let privacy: String

        var prefix: String { "\(windowSize)-\(appearance)-\(privacy)" }
    }

    private struct QAScreen {
        let sidebar: String
        let managementSegment: String?
        let ready: String
        let qa: String
    }

    private var currentVariant = QAVariant(
        windowSize: "1240x800",
        appearance: "light",
        privacy: "off"
    )

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    // MARK: - Screens

    private let mainScreens: [QAScreen] = [
        QAScreen(sidebar: "Übersicht", managementSegment: nil, ready: "screen-ready-dashboard", qa: "Dashboard"),
        QAScreen(sidebar: "Transaktionen", managementSegment: nil, ready: "screen-ready-transactions", qa: "Transactions"),
        QAScreen(sidebar: "Analyse", managementSegment: nil, ready: "screen-ready-analytics", qa: "Analytics"),
        QAScreen(sidebar: "Budgets", managementSegment: nil, ready: "screen-ready-budgets", qa: "Budgets"),
        QAScreen(sidebar: "Wiederkehrend", managementSegment: nil, ready: "screen-ready-recurring", qa: "Recurring"),
        QAScreen(sidebar: "Konten & Verbindungen", managementSegment: nil, ready: "screen-ready-accounts", qa: "Accounts"),
        QAScreen(sidebar: "Kategorien & Regeln", managementSegment: nil, ready: "screen-ready-categories", qa: "Categories"),
        QAScreen(sidebar: "Kategorien & Regeln", managementSegment: "Tags", ready: "screen-ready-tags", qa: "Tags"),
        QAScreen(sidebar: "Sammlungen", managementSegment: nil, ready: "screen-ready-pockets", qa: "Pockets")
    ]

    // MARK: - Matrix-Tests

    @MainActor
    func testCaptureWindowSizeAndAppearanceMatrix() {
        let windows = ["980x620", "1240x800", "1440x900"]
        let appearances = ["light", "dark"]

        for appearance in appearances {
            for window in windows {
                let variant = QAVariant(windowSize: window, appearance: appearance, privacy: "off")
                captureAllScreens(variant: variant, includeDetails: window == "1240x800")
            }
        }
    }

    /// Privacy ON separat, normale Screens bleiben unmaskiert,
    /// damit Betrags-Clipping geprüft werden kann.
    @MainActor
    func testCapturePrivacyOnScreens() {
        let variant = QAVariant(windowSize: "1240x800", appearance: "light", privacy: "on")

        let app = launchApp(variant: variant)
        defer { app.terminate() }

        for screen in mainScreens.prefix(3) {
            guard visit(app, screen: screen) else { continue }
            capture(app, name: screen.qa)
        }

        // Command Palette bei Privacy ON.
        captureCommandPalette(app)
    }

    /// Kurzer Smoke aller Screens in einer Variante (schneller Durchlauf).
    @MainActor
    func testCaptureAllScreens() {
        let variant = QAVariant(windowSize: "1240x800", appearance: "dark", privacy: "off")
        captureAllScreens(variant: variant, includeDetails: true)
    }

    /// Eigene Dialoge und Einstellungen, getrennt von den Hauptscreens.
    @MainActor
    func testCaptureSupplementalFlows() {
        let variant = QAVariant(windowSize: "1240x800", appearance: "dark", privacy: "off")
        let app = launchApp(variant: variant)
        defer { app.terminate() }
        captureSupplementalFlows(app)
    }

    /// README-Screenshots: englische Oberfläche mit erfundenen Demo-Daten
    /// in einem isolierten Store (`-screenshot-demo`), der Live-Store
    /// bleibt unberührt.
    @MainActor
    func testCaptureReadmeScreenshots() {
        for appearance in ["light", "dark"] {
            let variant = QAVariant(windowSize: "1280x800", appearance: appearance, privacy: "off")
            let app = launchApp(
                variant: variant,
                dataMode: "-screenshot-demo",
                extraArguments: ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            )
            defer { app.terminate() }

            // ⌘1…⌘6 folgen der Seitenleiste: Übersicht, Konten,
            // Transaktionen, Analyse, Budgets, Wiederkehrend.
            let screens = [
                ("1", "screen-ready-dashboard", "Overview"),
                ("3", "screen-ready-transactions", "Transactions"),
                ("4", "screen-ready-analytics", "Analytics"),
                ("5", "screen-ready-budgets", "Budgets"),
                ("6", "screen-ready-recurring", "Recurring")
            ]
            for (key, ready, name) in screens {
                app.typeKey(key, modifierFlags: .command)
                let readyElement = app.descendants(matching: .any)[ready].firstMatch
                XCTAssertTrue(readyElement.waitForExistence(timeout: 20), "Readiness-Signal '\(ready)' fehlt")
                settle()
                capture(app, name: "readme-\(name)")
            }
        }
    }

    /// Übernimmt während des Laufs Maus und Tastatur. Für Prüfungen
    /// nebenher den Demo-Modus im Hintergrund per Accessibility bedienen;
    /// diesen Lauf nur starten, wenn der Rechner frei ist.
    ///
    /// UI/UX-Durchlauf über die Zustände des Demo-Datensatzes
    /// (`DemoDataCoverageTests` stellt sicher, dass es sie gibt): offene und
    /// ausgeblendete Vorschläge, vorgemerkte und unkategorisierte Buchungen,
    /// Einstellungsreiter, halbe Fensterbreite. Screenshots unter
    /// `TMP/FinanceTrackerVisualQA/…-states-*.png` zur Sichtprüfung.
    @MainActor
    func testCaptureStateCoverage() {
        for variant in [
            QAVariant(windowSize: "1280x800", appearance: "light", privacy: "off"),
            QAVariant(windowSize: "840x800", appearance: "dark", privacy: "off")
        ] {
            let app = launchApp(variant: variant, dataMode: "-screenshot-demo", extraArguments: ["-AppleLanguages", "(de)"])
            defer { app.terminate() }

            for (key, ready, name) in [
                ("1", "screen-ready-dashboard", "overview"),
                ("2", "screen-ready-accounts", "accounts"),
                ("3", "screen-ready-transactions", "transactions"),
                ("4", "screen-ready-analytics", "analytics"),
                ("5", "screen-ready-budgets", "budgets"),
                ("6", "screen-ready-recurring", "recurring")
            ] {
                app.typeKey(key, modifierFlags: .command)
                XCTAssertTrue(app.descendants(matching: .any)[ready].firstMatch.waitForExistence(timeout: 20), "\(name) nicht bereit")
                settle()
                capture(app, name: "states-\(name)")
            }

            // Vorschläge: offen, einer ausgeblendet, wieder angezeigt.
            app.typeKey("6", modifierFlags: .command)
            let suggestionsTab = app.radioButtons.matching(NSPredicate(format: "label BEGINSWITH 'Vorschläge'")).firstMatch
            XCTAssertTrue(suggestionsTab.waitForExistence(timeout: 10), "Tab Vorschläge fehlt")
            // Segmente reagieren im macOS-UI-Test zuverlässig nur auf einen
            // Klick in ihre Mitte, nicht auf die Accessibility-Aktion.
            suggestionsTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            let dismiss = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Vorschlag' AND label ENDSWITH 'ausblenden'")).firstMatch
            XCTAssertTrue(dismiss.waitForExistence(timeout: 10), "Demo-Daten liefern keinen Vorschlag")
            settle()
            capture(app, name: "states-suggestions")
            dismiss.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            let hiddenGroup = app.descendants(matching: .any)["recurring-hidden-suggestions"].firstMatch
            XCTAssertTrue(hiddenGroup.waitForExistence(timeout: 10), "Ausgeblendete Vorschläge fehlen")
            // Klick auf den Zeilenanfang (Text), wie ein Nutzer es tut.
            hiddenGroup.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: 8)).click()
            settle()
            capture(app, name: "states-suggestions-hidden")
            let restore = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'wieder anzeigen' OR title CONTAINS[c] 'wieder anzeigen'")).firstMatch
            XCTAssertTrue(restore.waitForExistence(timeout: 10), "Wieder anzeigen fehlt")
            restore.click()
            XCTAssertTrue(hiddenGroup.waitForNonExistence(timeout: 10), "Vorschlag wurde nicht wiederhergestellt")

            // Einstellungen: alle Reiter.
            app.typeKey(",", modifierFlags: .command)
            for tab in ["Allgemein", "Datenschutz", "Konten", "Daten"] {
                let button = app.toolbars.buttons[tab].firstMatch
                XCTAssertTrue(button.waitForExistence(timeout: 10), "Einstellungsreiter \(tab) fehlt")
                button.click()
                settle()
                capture(app, window: app.windows[tab].firstMatch, name: "states-settings-\(tab)")
            }
            app.typeKey("w", modifierFlags: .command)
        }
    }

    @MainActor
    func testCaptureEmptyFirstRun() {
        let variant = QAVariant(windowSize: "1240x800", appearance: "light", privacy: "off")
        let app = launchApp(variant: variant, dataMode: "-ui-testing-empty")
        defer { app.terminate() }

        let ready = app.descendants(matching: .any)["screen-ready-dashboard"].firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 20), "Leerer First Run wurde nicht bereit")
        settle()
        capture(app, name: "FirstRun-EmptyDashboard")

        guard visit(app, screen: mainScreens[5]) else { return }
        capture(app, name: "FirstRun-EmptyAccounts")
    }

    @MainActor
    private func captureAllScreens(variant: QAVariant, includeDetails: Bool) {
        let app = launchApp(variant: variant)
        defer { app.terminate() }

        for screen in mainScreens {
            guard visit(app, screen: screen) else { continue }
            capture(app, name: screen.qa)
        }

        guard includeDetails else { return }

        // Transaction Detail (Inspector über Zeilen-Tap).
        guard visit(app, screen: mainScreens[1]) else { return }
        let merchant = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'transaction-row-'"))
            .firstMatch
        XCTAssertTrue(
            merchant.waitForExistence(timeout: 10),
            "Keine Transaktion aus der verbundenen Datenquelle gefunden"
        )
        merchant.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()
        let detailTitle = app.descendants(matching: .any)["transaction-detail-content"].firstMatch
        XCTAssertTrue(
            detailTitle.waitForExistence(timeout: 10),
            "Transaction Detail (Inspector) nicht geöffnet"
        )
        settle()
        capture(app, name: "TransactionDetail")

        // Command Palette (⌘K).
        captureCommandPalette(app)

        // Budget Detail im nativen Master-Detail-Inspector.
        guard visit(app, screen: mainScreens[3]) else { return }
        let budgetRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'budget-row-'"))
            .firstMatch
        guard ensureVisible(app, budgetRow, name: "Budget aus dem verbundenen Datenstand") else { return }
        openWithFallback(app, budgetRow) { self.budgetDetailVisible(app) }
        let didOpenBudgetDetail = budgetDetailVisible(app)
        XCTAssertTrue(
            didOpenBudgetDetail,
            "Budget-Detail-Inspector nicht geöffnet. Elementbaum:\n\(app.debugDescription.prefix(3000))"
        )
        settle()
        capture(app, name: "BudgetDetail")

        // Fixkosten-Detail im nativen Master-Detail-Inspector.
        guard visit(app, screen: mainScreens[4]) else { return }
        app.radioButtons["Zahlungspläne"].firstMatch.click()
        let commitmentRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'commitment-row-'"))
            .firstMatch
        guard ensureVisible(app, commitmentRow, name: "Zahlungsplan aus dem verbundenen Datenstand") else { return }
        openWithFallback(app, commitmentRow) { self.recurringDetailVisible(app) }
        let didOpenRecurringDetail = recurringDetailVisible(app)
        XCTAssertTrue(
            didOpenRecurringDetail,
            "Fixkosten-Detail-Inspector nicht geöffnet. Elementbaum:\n\(app.debugDescription.prefix(3000))"
        )
        settle()
        capture(app, name: "RecurringDetail")
    }

    @MainActor
    private func captureSupplementalFlows(_ app: XCUIApplication) {
        guard visit(app, screen: mainScreens[1]) else { return }
        let addTransaction = app.buttons["transaction-add-button"].firstMatch
        XCTAssertTrue(addTransaction.waitForExistence(timeout: 10), "Neue-Transaktion-Aktion fehlt")
        addTransaction.click()
        let transactionSheet = app.sheets.firstMatch
        XCTAssertTrue(transactionSheet.waitForExistence(timeout: 10), "Neue-Transaktion-Sheet wurde nicht geöffnet")
        settle()
        capture(app, name: "AddTransaction")
        let cancelTransaction = app.buttons["Abbrechen"].firstMatch
        cancelTransaction.click()
        XCTAssertTrue(transactionSheet.waitForNonExistence(timeout: 10), "Neue-Transaktion-Sheet wurde nicht geschlossen")

        guard visit(app, screen: mainScreens[5]) else { return }
        let addDataSource = app.buttons["account-add-source-button"].firstMatch
        XCTAssertTrue(addDataSource.waitForExistence(timeout: 10), "Datenquelle-hinzufügen-Aktion fehlt")
        addDataSource.click()
        let bankSource = app.buttons["data-source-bank"].firstMatch
        XCTAssertTrue(bankSource.waitForExistence(timeout: 10), "Datenquellen-Auswahl wurde nicht geöffnet")
        settle()
        capture(app, name: "AddDataSource")

        let importSource = app.buttons["data-source-file"].firstMatch
        XCTAssertTrue(importSource.waitForExistence(timeout: 5), "Import-Aktion fehlt in der Datenquellen-Auswahl")
        importSource.click()
        let filePicker = app.buttons["import-choose-file"].firstMatch
        XCTAssertTrue(filePicker.waitForExistence(timeout: 10), "Import-Screen wurde nicht geöffnet")
        settle()
        capture(app, name: "Import")
        let importDone = app.buttons["import-close"].firstMatch
        importDone.click()
        XCTAssertTrue(filePicker.waitForNonExistence(timeout: 10), "Import-Screen wurde nicht geschlossen")

        guard visit(app, screen: mainScreens[0]) else { return }
        let review = app.buttons["dashboard-review-queue"].firstMatch
        guard ensureVisible(app, review, name: "Prüflisten-Aktion im verbundenen Dashboard") else { return }
        review.click()
        // Die Bildschirmkennung überschreibt die Kennungen im Sheet; nur
        // Elemente in Tabellenzeilen behalten ihre eigene.
        let reviewSheet = app.sheets.firstMatch
        XCTAssertTrue(reviewSheet.waitForExistence(timeout: 10), "Prüfliste wurde nicht geöffnet")
        let reviewAction = reviewSheet.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'review-action-'"))
            .firstMatch
        XCTAssertTrue(reviewAction.waitForExistence(timeout: 10), "Prüfliste hat keine geladenen Einträge dargestellt")
        settle()
        capture(app, name: "Review")
        reviewSheet.buttons["Fertig"].firstMatch.click()
        XCTAssertTrue(reviewSheet.waitForNonExistence(timeout: 10), "Prüfliste wurde nicht geschlossen")

        captureSettings(app)
    }

    @MainActor
    private func captureSettings(_ app: XCUIApplication) {
        let settingsNavigation = app.descendants(matching: .any)["sidebar-Einstellungen"].firstMatch
        XCTAssertTrue(settingsNavigation.waitForExistence(timeout: 10), "Einstellungen fehlen in der Navigation")
        UITestLaunch.selectSidebarItem(settingsNavigation, in: app)

        // Das Fenster öffnet mit dem zuletzt gewählten Reiter.
        let settingsWindow = app.windows["com_apple_SwiftUI_Settings_window"].firstMatch
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: 10), "Einstellungsfenster wurde nicht geöffnet")
        settingsWindow.toolbars.buttons["Allgemein"].firstMatch.click()
        XCTAssertTrue(
            settingsWindow.popUpButtons["Basiswährung"].firstMatch.waitForExistence(timeout: 10)
                || settingsWindow.staticTexts["Basiswährung"].firstMatch.exists,
            "Allgemeine Einstellungen wurden nicht dargestellt"
        )
        settle()
        capture(app, window: settingsWindow, name: "Settings")
        settingsWindow.typeKey("w", modifierFlags: .command)
    }

    /// Klick, sonst Doppelklick, bis das Detail offen ist.
    @MainActor
    private func openWithFallback(_ app: XCUIApplication, _ element: XCUIElement, until condition: () -> Bool) {
        element.click()
        if waits(for: condition) { return }
        // Tabellenzeilen öffnen ihr Detail erst mit einem Doppelklick.
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()
        _ = waits(for: condition)
    }

    private func waits(for condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return false
    }

    @MainActor
    private func budgetDetailVisible(_ app: XCUIApplication) -> Bool {
        app.scrollViews["Budgetdetails"].firstMatch.exists
    }

    @MainActor
    private func recurringDetailVisible(_ app: XCUIApplication) -> Bool {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Details zu ' OR label == 'Zahlungsplandetails'"))
            .firstMatch.exists
    }

    /// Scrollt das Detail-Area, bis das Element existiert (List-Virtualisierung).
    @MainActor
    private func ensureVisible(_ app: XCUIApplication, _ element: XCUIElement, name: String) -> Bool {
        if element.waitForExistence(timeout: 10) { return true }
        let windowFrame = app.windows.firstMatch.frame
        let point = CGPoint(x: windowFrame.midX + windowFrame.width * 0.15, y: windowFrame.midY)
        for _ in 0..<5 {
            scrollWheel(at: point, lines: 3)
            if element.exists { return true }
        }
        XCTFail("\(name) nicht auffindbar (auch nach Scroll). Elementbaum:\n\(app.debugDescription.prefix(3000))")
        return false
    }

    /// Scroll-Wheel-Event an Bildschirmkoordinate (zuverlässiger Scroll).
    @MainActor
    private func scrollWheel(at point: CGPoint, lines: Int) {
        for _ in 0..<max(1, lines / 3) {
            let event = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .line,
                wheelCount: 1,
                wheel1: Int32(-3),
                wheel2: 0,
                wheel3: 0
            )
            event?.location = point
            event?.post(tap: .cghidEventTap)
            usleep(120_000)
        }
    }

    @MainActor
    private func captureCommandPalette(_ app: XCUIApplication) {
        app.typeKey("k", modifierFlags: .command)
        let searchTitle = app.textFields["Suchen"].firstMatch
        XCTAssertTrue(
            searchTitle.waitForExistence(timeout: 10),
            "Command Palette nicht über ⌘K geöffnet"
        )
        settle()
        capture(app, name: "CommandPalette")
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: - Harness-Helper

    @MainActor
    private func launchApp(
        variant: QAVariant,
        dataMode: String? = nil,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        currentVariant = variant
        UITestLaunch.quitDebugInstances()

        let app = UITestLaunch.application()
        app.launchArguments = [
            "-ui-testing-privacy-\(variant.privacy)",
            "-ui-testing-window", variant.windowSize,
            "-ui-testing-appearance", variant.appearance
        ]
        if let dataMode {
            app.launchArguments.insert(dataMode, at: 0)
        }
        app.launchArguments += extraArguments
        UITestLaunch.launchAndAwaitWindow(app, windowTimeout: 20)
        app.activate()
        assertWindowFrame(app.windows.firstMatch, matches: variant)
        return app
    }

    @MainActor
    @discardableResult
    private func visit(_ app: XCUIApplication, screen: QAScreen) -> Bool {
        let item = app.descendants(matching: .any)["sidebar-\(screen.sidebar)"].firstMatch
        guard item.waitForExistence(timeout: 15), item.isHittable else {
            XCTFail("Sidebar '\(screen.sidebar)' nicht gefunden")
            return false
        }
        UITestLaunch.selectSidebarItem(item, in: app)

        if let segment = screen.managementSegment {
            guard tapManagementSegment(app, title: segment) else { return false }
        }

        // Readiness deterministisch abwarten, kein sleep als primäre
        // Synchronisation. Exakte Identifier-Queries (keine teuren
        // Whole-Tree-Prädikate).
        let ready = app.descendants(matching: .any)[screen.ready].firstMatch
        let exists = ready.waitForExistence(timeout: 20)
        if exists {
            settle()
            return true
        }
        XCTFail("Readiness-Signal '\(screen.ready)' fehlt")
        return false
    }

    @MainActor
    private func tapManagementSegment(_ app: XCUIApplication, title: String) -> Bool {
        let candidates = [
            app.radioButtons[title].firstMatch,
            app.buttons[title].firstMatch
        ]
        for candidate in candidates where candidate.waitForExistence(timeout: 3) {
            if candidate.isHittable {
                candidate.click()
                return true
            }
        }
        XCTFail("Verwaltungssegment '\(title)' nicht gefunden oder nicht bedienbar")
        return false
    }

    @MainActor
    private func assertWindowFrame(_ window: XCUIElement, matches variant: QAVariant) {
        let dimensions = variant.windowSize.split(separator: "x").compactMap {
            Double($0).map { CGFloat($0) }
        }
        guard dimensions.count == 2 else {
            XCTFail("Ungültige erwartete Fenstergröße '\(variant.windowSize)'")
            return
        }

        let expectedWidth = dimensions[0]
        let expectedContentHeight = dimensions[1]
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let frame = window.frame
            if abs(frame.width - expectedWidth) <= 2,
               frame.height >= expectedContentHeight - 2,
               frame.height <= expectedContentHeight + 80 {
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        let frame = window.frame
        XCTAssertEqual(frame.width, expectedWidth, accuracy: 2, "Launch-Argument wurde nicht auf die Fensterbreite angewendet")
        XCTAssertGreaterThanOrEqual(frame.height, expectedContentHeight - 2, "Fenster ist niedriger als die angeforderte Content-Höhe")
        XCTAssertLessThanOrEqual(frame.height, expectedContentHeight + 80, "Fensterhöhe weicht stärker als die macOS-Titelleiste ab")
    }

    /// Kurze visuelle Settling-Zeit NACH dem echten Readiness-Signal.
    @MainActor
    private func settle() {
        usleep(600_000)
    }

    // MARK: - Screenshot

    @MainActor
    private func capture(
        _ app: XCUIApplication,
        window: XCUIElement? = nil,
        name: String
    ) {
        let window = window ?? app.windows.firstMatch
        XCTAssertTrue(window.exists, "Zielfenster für '\(name)' nicht vorhanden")

        // Nur das Zielfenster, kein Full-Screen.
        let screenshot = window.screenshot()

        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "QA-\(currentVariant.prefix)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)

        writeFile(screenshot: screenshot, fileName: "\(currentVariant.prefix)-\(name).png")
    }

    @discardableResult
    @MainActor
    private func writeFile(screenshot: XCUIScreenshot, fileName: String) -> Bool {
        let directory = outputDirectory()
        let url = directory.appendingPathComponent(fileName)
        do {
            try screenshot.pngRepresentation.write(to: url)
            return true
        } catch {
            // Datei-Ausgabe ist Sekundärkanal; xcresult-Attachment ist
            // verbindlich. Fehler darf den Test nicht brechen.
            print("VisualQA: PNG \(fileName) konnte nicht geschrieben werden: \(error)")
            return false
        }
    }

    private func outputDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinanceTrackerVisualQA", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
