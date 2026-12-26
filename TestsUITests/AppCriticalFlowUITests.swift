import XCTest

/// Kritische Navigation-Flows mit strikten Assertions.
///
/// Pflicht-UI darf nicht still übersprungen werden. Direkt aus Xcode
/// gestartet lesen die Flows den Live-Store mit der eingerichteten
/// Enable-Banking-Mock-Verbindung; über `Scripts/mac-ui-tests.sh` laufen sie
/// mit der isolierten Screenshot-Demo. Künstliche Zustände sind immer isoliert:
/// - `-ui-testing-empty` → garantiert leere Datenbank
/// - `-ui-testing-error-storage` → simulierter Storage-Fehler
final class AppCriticalFlowUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() {
        let launchedApp = app
        app = nil
        MainActor.assumeIsolated {
            launchedApp?.terminate()
        }
        super.tearDown()
    }

    // MARK: - Helpers

    @MainActor
    @discardableResult
    private func launchApp(arguments: [String] = []) -> XCUIApplication {
        UITestLaunch.quitDebugInstances()

        let app = UITestLaunch.application()
        app.launchArguments = arguments
        UITestLaunch.launchAndAwaitWindow(app)
        self.app = app
        return app
    }

    @MainActor
    private func sidebarItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        // Deterministischer Matcher: Die Sidebar-Items führen den
        // accessibilityIdentifier "sidebar-<Titel>" (siehe MacRootView).
        // Ein nackter Titel-Lookup würde z. B. die Dashboard-Karte
        // "Budgets" statt der Sidebar-Row treffen.
        app.descendants(matching: .any)["sidebar-\(title)"].firstMatch
    }

    /// Öffnet einen Sidebar-Eintrag und schlägt fehl, wenn er fehlt.
    @MainActor
    private func openSection(_ app: XCUIApplication, _ title: String) {
        let item = sidebarItem(app, title)
        guard item.waitForExistence(timeout: 20) else {
            XCTFail("Pflicht-Navigation '\(title)' fehlt in der Sidebar. Elementbaum:\n\(app.debugDescription.prefix(3000))")
            return
        }
        UITestLaunch.selectSidebarItem(item, in: app)
    }

    @MainActor
    private func assertExists(_ element: XCUIElement, _ description: String, timeout: TimeInterval = 5) {
        XCTAssertTrue(
            element.waitForExistence(timeout: timeout),
            "Erwartetes UI nicht gefunden: \(description)"
        )
    }

    @MainActor
    private func firstTransactionRowAnchor(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'transaction-row-'"))
            .firstMatch
    }

    // MARK: - Privacy Mode (WP1)

    @MainActor
    func testPrivacyOnMasksDashboardAmounts() {
        let app = launchApp(arguments: ["-ui-testing-privacy-on"])

        // Maskierte Beträge sind sichtbar.
        let mask = app.staticTexts["•••"].firstMatch
        assertExists(mask, "Maskierte Beträge auf dem Dashboard")

        // VoiceOver-Labels dürfen den Betrag nicht weiterlesen: Die Row-
        // Accessibility läuft über PrivacyAwareMoney ("Betrag verborgen").
        let hiddenLabel = app.buttons.matching(
            NSPredicate(format: "label CONTAINS 'Betrag verborgen'")
        ).firstMatch
        assertExists(hiddenLabel, "Privacy-sicheres Accessibility-Label auf Dashboard-Rows")
    }

    @MainActor
    func testPrivacyOnMasksTransactionRows() {
        let app = launchApp(arguments: ["-ui-testing-privacy-on"])
        openSection(app, "Transaktionen")

        // SwiftUI-Tables exponieren Zellinhalte als value: Die Betrags-Spalte
        // liefert das Privacy-A11y-Statement statt des echten Betrags.
        let hiddenValue = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value == 'Betrag verborgen' OR label == 'Betrag verborgen'"))
            .firstMatch
        assertExists(hiddenValue, "Privacy-sichere Betrags-Zelle in der Transaktions-Tabelle", timeout: 10)
    }

    // MARK: - Deterministische Launch States

    @MainActor
    func testStorageErrorLaunchShowsRecoveryScreen() {
        let app = launchApp(arguments: ["-ui-testing-error-storage"])

        let recovery = app.staticTexts["Daten konnten nicht geöffnet werden"]
        assertExists(recovery, "Storage-Recovery-Screen bei -ui-testing-error-storage")

        let retryButton = app.buttons["Erneut versuchen"]
        assertExists(retryButton, "Wiederholen-Aktion im Recovery-Screen")
    }

    @MainActor
    func testEmptyLaunchShowsNoAccountsAnywhere() {
        let app = launchApp(arguments: ["-ui-testing-empty"])
        openSection(app, "Konten & Verbindungen")

        let emptyTitle = app.staticTexts["Noch keine Konten"]
        assertExists(emptyTitle, "Empty State der Konten bei leerer Datenbank")

        let addSourceButton = app.buttons.matching(
            NSPredicate(format: "label == 'Daten hinzufügen'")
        ).firstMatch
        assertExists(addSourceButton, "Datenquelle-hinzufügen-Aktion im Empty State")
    }

    // MARK: - Add Data Source Flows

    @MainActor
    func testAddDataSourceBankFlowNavigatesForwardAndBack() {
        let app = launchApp()
        openSection(app, "Konten & Verbindungen")

        openAddDataSourceSheet(app)
        tapButton(app, "data-source-bank")

        // Mit gespeicherten Zugangsdaten springt der Flow direkt zur
        // Bankauswahl; ohne Credentials zeigt er die Zugangsdaten-Form.
        let credentialsHeader = app.buttons["Schlüsseldatei auswählen …"].firstMatch
        let countryPicker = app.popUpButtons["Land"].firstMatch
        XCTAssertTrue(
            credentialsHeader.waitForExistence(timeout: 10) || countryPicker.waitForExistence(timeout: 10),
            "Bank-Flow zeigt weder Zugangsdaten noch die Enable-Banking-Bankauswahl"
        )

        // Expliziter Zurück-Button (DoD Navigation: Jeder Push kann zurück)
        let backButton = app.buttons["Zurück"]
        assertExists(backButton, "Zurück-Button im Bank-Flow", timeout: 5)
        backButton.click()

        assertExists(
            app.buttons["data-source-bank"],
            "Rückkehr zum Source Picker nach Back",
            timeout: 10
        )
        closeAddDataSourceSheet(app)
    }

    // MARK: - Transactions

    @MainActor
    func testTransactionDetailOpens() {
        let app = launchApp()
        openSection(app, "Transaktionen")

        // macOS 26 exponiert SwiftUI-Table-Zeilen nicht als tableRows:
        // Doppelklick per Koordinate auf den Händler-Text der ersten Zeile.
        let merchantText = firstTransactionRowAnchor(app)
        assertExists(merchantText, "Händler-Text der ersten Tabellenzeile", timeout: 20)
        merchantText.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()

        assertExists(app.descendants(matching: .any)["transaction-detail-content"].firstMatch, "Transaktionsdetail im Inspector", timeout: 10)
    }

    // MARK: - Dashboard

    @MainActor
    func testDashboardTransactionDetailSheetOpenAndClose() {
        let app = launchApp()
        openSection(app, "Übersicht")

        let transaction = app.buttons["dashboard.transactionRow"].firstMatch
        assertExists(transaction, "Buchung in der Übersicht", timeout: 30)
        transaction.click()

        let detail = app.descendants(matching: .any)["transaction-detail-content"].firstMatch
        assertExists(detail, "Buchungsdetail", timeout: 10)
        let technicalDetails = app.buttons["transaction-technical-details"].firstMatch
        assertExists(technicalDetails, "Technische Details")
        technicalDetails.click()
        XCTAssertEqual(technicalDetails.value as? String, "Ausgeklappt")
        technicalDetails.click()
        XCTAssertEqual(technicalDetails.value as? String, "Eingeklappt")
        app.buttons["Fertig"].firstMatch.click()
        XCTAssertFalse(detail.exists)
    }

    @MainActor
    func testReviewQueueOpenAndClose() {
        let app = launchApp()
        openSection(app, "Übersicht")
        let review = app.buttons["dashboard-review-queue"].firstMatch
        assertExists(review, "Prüfliste im verbundenen Datenstand")
        review.click()
        let doneButton = app.buttons["Fertig"].firstMatch
        assertExists(doneButton, "Prüfliste mit Fertig-Aktion")
        doneButton.click()
    }

    // MARK: - Analytics

    @MainActor
    func testAnalyticsFilterControlsPresent() {
        let app = launchApp()
        openSection(app, "Analyse")
        // Die Filter stehen auf dem Mac direkt in der Kopfzeile.
        for label in ["Zeitraum für die Analyse", "Kontenfilter", "Kategorienfilter", "Quellenfilter"] {
            assertExists(app.descendants(matching: .any)[label].firstMatch, label)
        }
    }

    // MARK: - Budgets

    @MainActor
    func testBudgetAddAndCancel() {
        let app = launchApp()
        openSection(app, "Budgets")

        // macOS exponiert Toolbar-Buttons mit Symbol+Text als AXDescription
        // der accessibilityIdentifier ist der stabile Matcher.
        let addButton = app.buttons["Budget anlegen"].firstMatch
        assertExists(addButton, "Budget hinzufügen Aktion")
        addButton.click()

        let cancelButton = app.buttons["Abbrechen"]
        assertExists(cancelButton, "Abbrechen im Budget-Formular")
        cancelButton.click()
    }

    // MARK: - Categories

    @MainActor
    func testCategoriesScreenLoads() {
        let app = launchApp()
        openSection(app, "Kategorien & Regeln")

        assertExists(app.descendants(matching: .any)["screen-ready-categories"].firstMatch, "Kategorien", timeout: 20)

        let automationTab = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Regeln'")).firstMatch
        assertExists(automationTab, "Regeln-Tab")
        automationTab.click()

        assertExists(app.buttons["Neue Regel"].firstMatch, "Regel anlegen im Regeln-Tab")
    }

    // MARK: - Core Sections Smoke (strikt)

    @MainActor
    func testAllCoreSidebarSectionsExistAndRespond() {
        let app = launchApp()

        let sidebarSections = [
            ("Übersicht", "screen-ready-dashboard"),
            ("Transaktionen", "screen-ready-transactions"),
            ("Analyse", "screen-ready-analytics"),
            ("Budgets", "screen-ready-budgets"),
            ("Sammlungen", "screen-ready-pockets"),
            ("Wiederkehrend", "screen-ready-recurring"),
            ("Konten & Verbindungen", "screen-ready-accounts")
        ]
        for (section, readyIdentifier) in sidebarSections {
            let item = sidebarItem(app, section)
            XCTAssertTrue(item.waitForExistence(timeout: 5), "Sidebar-Sektion '\(section)' fehlt")
            UITestLaunch.selectSidebarItem(item, in: app)
            XCTAssertTrue(
                app.descendants(matching: .any)[readyIdentifier].firstMatch.waitForExistence(timeout: 20),
                "Sektionsinhalt '\(section)' wurde nicht bereit"
            )
        }

        openSection(app, "Kategorien & Regeln")
        assertExists(
            app.descendants(matching: .any)["screen-ready-categories"].firstMatch,
            "Kategorien & Regeln",
            timeout: 20
        )
        // Tags sind ein Segment in „Kategorien", kein Sidebar-Eintrag.
        let tagsTab = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Tags'")).firstMatch
        assertExists(tagsTab, "Tags-Segment")
        tagsTab.click()
        assertExists(
            app.descendants(matching: .any)["screen-ready-tags"].firstMatch,
            "Tags",
            timeout: 20
        )
    }

    // MARK: - Private Sheet Helpers

    @MainActor
    private func openAddDataSourceSheet(_ app: XCUIApplication) {
        let addButton = app.buttons["account-add-source-button"].firstMatch
        assertExists(addButton, "Daten hinzufügen Button")
        addButton.click()
        assertExists(
            app.buttons["data-source-bank"],
            "Geöffnetes Add-Data-Source-Sheet"
        )
    }

    @MainActor
    private func closeAddDataSourceSheet(_ app: XCUIApplication) {
        let cancelButton = app.buttons["Abbrechen"].firstMatch
        assertExists(cancelButton, "Abbrechen im Add-Data-Source-Sheet")
        cancelButton.click()
    }

    @MainActor
    private func tapButton(_ app: XCUIApplication, _ label: String) {
        let button = app.buttons[label].firstMatch
        assertExists(button, "Button '\(label)'")
        button.click()
    }
}
