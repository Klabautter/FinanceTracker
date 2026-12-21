#if os(iOS)
import XCTest

/// Ausschließlich mit der isolierten Screenshot-Demo.
@MainActor
final class PlanFlowUITests: XCTestCase {
    private func openPlan(hidden: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", hidden ? "-ui-testing-privacy-on" : "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        tap(app.tabBars.buttons["Plan"].firstMatch)
        XCTAssertTrue(app.buttons["home-forecast-info"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["plan-settled"].waitForExistence(timeout: 8))
        return app
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        element.tap()
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Plan-" + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testPlanAndSettledBookings() {
        let app = openPlan()
        let suggestions = app.buttons["plan-suggestions"]
        XCTAssertTrue(suggestions.waitForExistence(timeout: 5))
        capture("Overview", app)
        tap(app.buttons["plan-settled"])
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'plan-settled-row-'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        capture("Settled", app)
        tap(first)
        tap(app.navigationBars["Transaktionsdetails"].buttons["Fertig"].firstMatch)
        tap(app.buttons["plan-settled-done"])
        let before = suggestions.label
        tap(suggestions)
        tap(app.navigationBars["Vorschläge"].buttons["Fertig"].firstMatch)
        XCTAssertTrue(suggestions.waitForExistence(timeout: 5))
        XCTAssertEqual(before, suggestions.label)
    }

    func testCalculationAndOwnAmount() {
        let app = openPlan()
        let hero = app.buttons["home-forecast-info"]
        tap(hero)
        let calculation = app.navigationBars["So wird gerechnet"]
        XCTAssertTrue(calculation.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["plan-calculation-result"].firstMatch.waitForExistence(timeout: 5))
        capture("Calculation", app)
        tap(calculation.buttons["Fertig"].firstMatch)

        let original = hero.label
        XCTAssertTrue(app.descendants(matching: .any)["plan-usage-bar"].firstMatch.waitForExistence(timeout: 5))
        tap(app.buttons["plan-amount"])
        let field = app.textFields["plan-amount-field"]
        // Ungültige Eingabe bleibt sichtbar und ändert nichts.
        tap(field)
        field.typeText("0")
        tap(app.buttons["plan-amount-save"].firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["plan-amount-error"].firstMatch.waitForExistence(timeout: 5))
        field.typeText(XCUIKeyboardKey.delete.rawValue + "9999")
        tap(app.buttons["plan-amount-save"].firstMatch)
        let updated = expectation(for: NSPredicate(format: "label != %@", original), evaluatedWith: hero)
        wait(for: [updated], timeout: 8)
        XCTAssertTrue(app.buttons["plan-amount"].label.contains("9.999"))
        capture("OwnAmount", app)

        tap(app.buttons["plan-amount"])
        tap(app.buttons["plan-amount-remove"].firstMatch)
        let restored = expectation(for: NSPredicate(format: "label == %@", original), evaluatedWith: hero)
        wait(for: [restored], timeout: 8)
    }

    func testOpenPaymentAndWhatIf() {
        let app = openPlan()
        let forecast = app.buttons["home-forecast-info"]
        let original = forecast.label
        tap(app.buttons["plan-add"])
        tap(app.buttons["Wiederkehrender Eintrag"].firstMatch)
        let name = app.textFields["Name (z. B. Miete, Spotify)"].firstMatch
        tap(name)
        name.typeText("Strom")
        let amount = app.textFields["Betrag (z. B. 10,99)"].firstMatch
        tap(amount)
        amount.typeText("80")
        tap(app.buttons["Speichern"].firstMatch)
        let payment = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'plan-payment-' AND label CONTAINS 'Strom'"
        )).firstMatch
        XCTAssertTrue(payment.waitForExistence(timeout: 8))
        let updated = expectation(for: NSPredicate(format: "label != %@", original), evaluatedWith: forecast)
        wait(for: [updated], timeout: 8)
        let planned = forecast.label
        capture("Open", app)
        tap(payment)
        tap(app.navigationBars["Bearbeiten"].buttons["Abbrechen"].firstMatch)
        tap(forecast)
        tap(app.buttons["dashboard-what-if"].firstMatch)
        let toggle = app.switches.firstMatch
        tap(toggle)
        XCTAssertTrue(app.buttons["Zurücksetzen"].firstMatch.waitForExistence(timeout: 5))
        capture("WhatIf", app)
        tap(app.navigationBars["Was wäre, wenn …"].buttons["Fertig"].firstMatch)
        XCTAssertTrue(forecast.waitForExistence(timeout: 5))
        XCTAssertEqual(planned, forecast.label)
        XCTAssertTrue(payment.exists)
    }

    /// Ohne Gehalt: erst nur die Ausgaben, dann der eigene Betrag.
    func testPlanWithoutSalary() {
        let app = openPlan()
        let hero = app.buttons["home-forecast-info"]
        let original = hero.label
        tap(app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'plan-payment-' AND label CONTAINS 'Gehalt'"
        )).firstMatch)
        let pause = app.descendants(matching: .any)["recurring-detail-pause"].firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        let toggle = pause.switches.firstMatch
        (toggle.exists ? toggle : pause).tap()
        tap(app.navigationBars["Bearbeiten"].buttons["Abbrechen"].firstMatch)
        let paused = expectation(for: NSPredicate(format: "label != %@", original), evaluatedWith: hero)
        wait(for: [paused], timeout: 8)
        XCTAssertTrue(hero.label.contains("ausgegeben"), hero.label)
        XCTAssertFalse(app.descendants(matching: .any)["plan-usage-bar"].firstMatch.exists)
        capture("NoAmount", app)

        tap(app.buttons["plan-amount"])
        let field = app.textFields["plan-amount-field"]
        tap(field)
        field.typeText("2500")
        capture("AmountSheet", app)
        tap(app.buttons["plan-amount-save"].firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["plan-usage-bar"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(hero.label.contains("noch frei"), hero.label)
        capture("OwnAmountWithoutSalary", app)
        tap(app.tabBars.buttons["Übersicht"].firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["home-pace-chart"].firstMatch.waitForExistence(timeout: 5))
        capture("Home", app)
    }

    func testPlanKeepsCurrentMonthDuringDashboardHistory() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        let hero = app.descendants(matching: .any)["home-forecast-info"].firstMatch
        XCTAssertTrue(hero.waitForExistence(timeout: 10))
        let current = hero.label
        hero.swipeRight()
        let history = expectation(for: NSPredicate(format: "label != %@", current), evaluatedWith: hero)
        wait(for: [history], timeout: 6)
        let previous = hero.label
        tap(app.tabBars.buttons["Plan"].firstMatch)
        XCTAssertTrue(app.buttons["plan-settled"].waitForExistence(timeout: 8))
        tap(app.buttons["home-forecast-info"])
        tap(app.navigationBars["So wird gerechnet"].buttons["Fertig"].firstMatch)
        tap(app.tabBars.buttons["Übersicht"].firstMatch)
        XCTAssertTrue(hero.waitForExistence(timeout: 6))
        XCTAssertEqual(hero.label, previous)
    }

    func testPrivacyMasksForecastAndSettledBookings() {
        let app = openPlan(hidden: true)
        let forecast = app.buttons["home-forecast-info"]
        XCTAssertFalse(forecast.label.contains("€"))
        XCTAssertFalse(app.buttons["plan-amount"].label.contains("€"))
        capture("Private", app)
        tap(app.buttons["plan-settled"])
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'plan-settled-row-'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        for row in rows.allElementsBoundByIndex {
            XCTAssertFalse(row.label.contains("€"))
        }
        capture("PrivateSettled", app)
    }
}
#endif
