#if os(iOS)
import XCTest

/// Nur die isolierte Demo. Im Vormonat gibt es Gehalt und Ausgaben.
@MainActor
final class AnalyticsFlowUITests: XCTestCase {
    private func openAnalysis(hidden: Bool) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", hidden ? "-ui-testing-privacy-on" : "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        tap(app.tabBars.buttons["Analyse"].firstMatch)
        XCTAssertTrue(app.buttons["analytics-spending-total"].waitForExistence(timeout: 10))
        return app
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 6))
        element.tap()
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testMonthAndFilterSurviveBookingsAndDetail() throws {
        let app = openAnalysis(hidden: false)
        defer { app.terminate() }
        let buttons = app.buttons
        let total = buttons["analytics-spending-total"]
        let original = try XCTUnwrap(total.value as? String)
        capture("Analyse", app)
        let calendar = Calendar.current
        let start = try XCTUnwrap(calendar.dateInterval(of: .month, for: Date())?.start)
        let previous = try XCTUnwrap(calendar.date(byAdding: .month, value: -1, to: start))
        let month = calendar.component(.month, from: previous)
        tap(buttons["analytics-month-picker"])
        tap(buttons["analytics-month-option-\(month)"])
        XCTAssertTrue(buttons["analytics-month-clear"].waitForExistence(timeout: 4))
        XCTAssertNotEqual(total.value as? String, original)
        capture("Analyse-Monat", app)

        tap(buttons["analytics-filter"])
        tap(buttons["analytics-account-filter"])
        tap(buttons["analytics-account-10000000-0000-0000-0000-000000000001"].firstMatch)
        tap(buttons["Fertig"].firstMatch)
        let active = buttons["analytics-active-filters"]
        XCTAssertTrue(active.waitForExistence(timeout: 6))
        XCTAssertTrue(active.label.contains("Girokonto"))
        let filtered = try XCTUnwrap(total.value as? String)
        capture("Analyse-Filter", app)
        tap(buttons["analytics-bookings"])
        let scope = app.staticTexts["analytics-bookings-scope"]
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        XCTAssertTrue(scope.label.contains("Girokonto"))
        let monthName = previous.formatted(.dateTime.month(.wide).locale(Locale(identifier: "de_DE")))
        XCTAssertTrue(scope.label.contains(monthName))
        capture("Analyse-Buchungen", app)
        let first = buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drilldown-row-'")).firstMatch
        tap(first)
        let detail = app.navigationBars["Transaktionsdetails"].firstMatch
        tap(detail.buttons["Fertig"])
        tap(buttons["drilldown-done"])
        XCTAssertTrue(active.waitForExistence(timeout: 5))
        XCTAssertEqual(total.value as? String, filtered)
        tap(buttons["analytics-category-0"])
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        XCTAssertTrue(scope.label.contains(monthName) && scope.label.contains("Girokonto"))
        tap(buttons["drilldown-done"])
        tap(active)
        tap(buttons["analytics-month-clear"])
        XCTAssertEqual(total.value as? String, original)
        tap(total)
        capture("Analyse-Saldo", app)
        tap(buttons["analytics-balance-bookings"])
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
    }

    func testPrivateChartSelection() {
        let app = openAnalysis(hidden: true)
        defer { app.terminate() }
        let total = app.buttons["analytics-spending-total"]
        XCTAssertEqual(total.value as? String, "Betrag verborgen")
        XCTAssertFalse(app.buttons["analytics-percent"].exists)
        capture("Analyse-Privat", app)
        let chart = app.descendants(matching: .any)["analytics-month-chart"].firstMatch
        XCTAssertTrue(chart.waitForExistence(timeout: 6))
        chart.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["analytics-month-clear"].waitForExistence(timeout: 4))
        XCTAssertEqual(total.value as? String, "Betrag verborgen")
        tap(app.buttons["analytics-month-clear"])
        XCTAssertTrue(app.buttons["analytics-month-picker"].waitForExistence(timeout: 5))
    }

    func testRangePercentagesAndChartTap() throws {
        let app = openAnalysis(hidden: false)
        defer { app.terminate() }
        let period = app.buttons["analytics-period"]
        tap(period)
        tap(app.buttons["analytics-period-Letzte 3 Monate"])
        let months = app.buttons.matching(identifier: "analytics-month-chart")
        XCTAssertTrue(months.firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(months.count, 3)
        let selected = months.element(boundBy: 1)
        let month = try XCTUnwrap(selected.label.split(separator: ":").first)
        selected.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["analytics-month-clear"].waitForExistence(timeout: 4))
        XCTAssertEqual(period.label, String(month))
        let first = app.buttons["analytics-category-0"]
        XCTAssertTrue(first.label.contains("€"))
        tap(app.buttons["analytics-percent"])
        XCTAssertTrue(first.label.contains("%"))
        capture("Analyse-Anteile", app)
        selected.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["analytics-month-picker"].waitForExistence(timeout: 4))
        XCTAssertTrue(first.label.contains("%"))
    }
}
#endif
