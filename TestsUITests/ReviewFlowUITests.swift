#if os(iOS)
import XCTest

/// Ausschließlich die lokale Screenshot-Demo, keine Benutzerdaten.
@MainActor
final class ReviewFlowUITests: XCTestCase {
    private func openQueue(hidden: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", hidden ? "-ui-testing-privacy-on" : "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        let link = app.buttons["dashboard-review-queue"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        if !link.isHittable { app.swipeUp() }
        tap(link)
        XCTAssertTrue(app.buttons["review-bulk"].waitForExistence(timeout: 8))
        return app
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        element.tap()
    }

    private func button(_ app: XCUIApplication, _ prefix: String, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", prefix, name)).firstMatch
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Review-" + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testChooseAnotherCategoryAndUndo() {
        let app = openQueue()
        let studio = button(app, "review-category-", "Studio Lindner")
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        XCTAssertTrue(studio.label.contains("Freizeit"))
        capture("Queue", app)
        tap(studio)
        let search = app.textFields["review-category-search"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let remember = app.switches["review-remember"].firstMatch
        XCTAssertEqual(remember.value as? String, "0")
        capture("Picker", app)
        tap(search)
        search.typeText("Leben")
        tap(button(app, "review-choice-", "Lebensmittel"))
        XCTAssertTrue(studio.waitForNonExistence(timeout: 5))
        tap(app.buttons["review-undo"])
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        tap(studio)
        XCTAssertTrue(remember.waitForExistence(timeout: 5))
        XCTAssertEqual(remember.value as? String, "0")
        tap(app.buttons["review-create-category"])
        let name = app.textFields["Kategoriename"].firstMatch
        tap(name)
        name.typeText("Studioausgaben")
        tap(app.buttons["Speichern"].firstMatch)
        XCTAssertTrue(studio.waitForNonExistence(timeout: 5))
        tap(app.buttons["review-undo"])
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
    }

    func testRememberIsOptInForEachMerchant() {
        let app = openQueue()
        let kiosk = button(app, "review-category-", "Kiosk am Platz")
        tap(kiosk)
        let remember = app.switches["review-remember"].firstMatch
        XCTAssertTrue(remember.waitForExistence(timeout: 5))
        XCTAssertEqual(remember.value as? String, "0")
        remember.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(remember.value as? String, "1")
        tap(button(app, "review-choice-", "Lebensmittel"))
        XCTAssertTrue(kiosk.waitForNonExistence(timeout: 5))
        tap(button(app, "review-category-", "Studio Lindner"))
        XCTAssertTrue(remember.waitForExistence(timeout: 5))
        XCTAssertEqual(remember.value as? String, "0")
        tap(app.buttons["Schließen"].firstMatch)
        tap(app.buttons["review-undo"])
        XCTAssertTrue(kiosk.waitForExistence(timeout: 5))
    }

    func testFinishAndRestoreLastEntry() {
        let app = openQueue()
        tap(app.buttons["review-bulk"])
        tap(app.buttons["Nur diese 2 Buchungen"].firstMatch)
        XCTAssertTrue(app.buttons["review-bulk"].waitForNonExistence(timeout: 6))
        tap(button(app, "review-entry-", "Unbekannter Händler"))
        tap(button(app, "review-choice-", "Lebensmittel"))
        tap(button(app, "review-action-", "Starbucks"))
        tap(button(app, "review-action-", "Amazon"))
        XCTAssertTrue(app.staticTexts["review-complete"].waitForExistence(timeout: 6))
        capture("Complete", app)
        tap(app.buttons["review-undo"])
        XCTAssertTrue(button(app, "review-action-", "Amazon").waitForExistence(timeout: 5))
        XCTAssertFalse(button(app, "review-action-", "Starbucks").exists)
        tap(button(app, "review-entry-", "Amazon"))
        XCTAssertTrue(app.staticTexts["Shopping"].firstMatch.waitForExistence(timeout: 5))
    }

    func testMaskedAmountsAndDirectAccept() {
        let app = openQueue(hidden: true)
        let kiosk = button(app, "review-entry-", "Kiosk am Platz")
        XCTAssertTrue(kiosk.waitForExistence(timeout: 5))
        XCTAssertFalse(kiosk.label.contains("5,60"))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '6,85'")).firstMatch.exists)
        capture("Hidden", app)
        tap(button(app, "review-action-", "Kiosk am Platz"))
        XCTAssertTrue(kiosk.waitForNonExistence(timeout: 5))
        tap(app.buttons["review-undo"])
        XCTAssertTrue(kiosk.waitForExistence(timeout: 5))
    }
}
#endif
