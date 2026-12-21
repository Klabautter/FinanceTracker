#if os(iOS)
import XCTest

/// Ausschließlich die isolierte Demo. Sie enthält heute immer eine
/// vorgemerkte REWE-Buchung, unabhängig vom Kalendertag des Laufs.
@MainActor
final class DashboardDayUITests: XCTestCase {
    func testScrubbingKeepsTheDayAndVerticalSwipesScroll() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        defer { app.terminate() }

        let chart = app.descendants(matching: .any)["home-pace-chart"].firstMatch
        XCTAssertTrue(chart.waitForExistence(timeout: 12))
        let start = chart.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let first = chart.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: first)
        let clear = app.buttons["home-day-clear"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        let firstDay = Calendar.current.dateInterval(of: .month, for: Date())!.start
        let date = firstDay.formatted(.dateTime.day().month().year().locale(Locale(identifier: "de_DE")))
        XCTAssertTrue((chart.value as? String)?.contains(date) == true)
        clear.tap()
        XCTAssertTrue(app.buttons["home-day-picker"].firstMatch.waitForExistence(timeout: 4))

        let initialY = chart.frame.midY
        let middle = chart.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -170)))
        XCTAssertLessThan(chart.frame.midY, initialY - 40)
        XCTAssertFalse(clear.exists)
    }

    func testChartSelectionOpensBookingsAndPreservesDay() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", "-ui-testing-privacy-on"]
        UITestLaunch.launchAndAwaitWindow(app)
        defer { app.terminate() }

        let chart = app.descendants(matching: .any)["home-pace-chart"].firstMatch
        XCTAssertTrue(chart.waitForExistence(timeout: 12))
        XCTAssertEqual(chart.value as? String, "Beträge verborgen")
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.component(.day, from: now)
        let previous = calendar.date(byAdding: .month, value: -1, to: now)!
        let days = max(calendar.range(of: .day, in: .month, for: now)!.count,
                       calendar.range(of: .day, in: .month, for: previous)!.count)
        let x = CGFloat(today - 1) / CGFloat(days - 1)
        chart.coordinate(withNormalizedOffset: CGVector(dx: min(0.995, max(0.005, x)), dy: 0.5)).tap()

        let bookings = app.buttons["home-day-bookings"].firstMatch
        XCTAssertTrue(bookings.waitForExistence(timeout: 6))
        let selection = bookings.label
        XCTAssertFalse(selection.contains("€"))
        bookings.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'home-day-row-' AND label CONTAINS 'REWE'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        XCTAssertTrue(row.label.contains("Vorgemerkt"))
        XCTAssertFalse(row.label.contains("23,40"))
        row.tap()
        let detail = app.navigationBars["Transaktionsdetails"].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 6))
        detail.buttons["Fertig"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        app.buttons["home-day-done"].firstMatch.tap()
        XCTAssertTrue(bookings.waitForExistence(timeout: 6))
        XCTAssertEqual(bookings.label, selection)
        app.buttons["home-day-clear"].firstMatch.tap()

        let picker = app.buttons["home-day-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 4))
        picker.tap()
        app.buttons["home-day-option-\(today)"].firstMatch.tap()
        XCTAssertTrue(bookings.waitForExistence(timeout: 4))
        XCTAssertEqual(bookings.label, selection)
    }
}
#endif
