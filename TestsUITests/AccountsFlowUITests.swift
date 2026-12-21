#if os(iOS)
import XCTest

/// Die Demo enthält fünf Konten mit Stand und eine Mastercard nur mit Buchungen.
@MainActor
final class AccountsFlowUITests: XCTestCase {
    private func capture(_ name: String, in app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func openAccounts(hidingAmounts: Bool) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-screenshot-demo", hidingAmounts ? "-ui-testing-privacy-on" : "-ui-testing-privacy-off"]
        UITestLaunch.launchAndAwaitWindow(app)
        let accounts = app.buttons["Alle Konten"].firstMatch
        XCTAssertTrue(accounts.waitForExistence(timeout: 10))
        accounts.tap()
        XCTAssertTrue(app.navigationBars["Konten"].waitForExistence(timeout: 5))
        return app
    }

    func testMissingBalanceHasSeparateDetailAndSetActions() {
        let app = openAccounts(hidingAmounts: false)
        defer { app.terminate() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'account-detail-'"))
        let card = rows.matching(NSPredicate(format: "label CONTAINS 'Mastercard'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 6))
        XCTAssertEqual(rows.count, 6)
        XCTAssertFalse(card.label.contains("€"))
        XCTAssertTrue(card.isHittable)
        capture("Konten", in: app)
        let info = app.buttons["accounts-liquidity-info"]
        XCTAssertTrue(info.isHittable)
        info.tap()
        XCTAssertTrue(app.staticTexts["Anteile am Guthaben"].waitForExistence(timeout: 5))
        capture("Konten-Anteile", in: app)
        app.buttons["Fertig"].firstMatch.tap()
        let setBalance = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'account-set-balance-'")).firstMatch
        XCTAssertTrue(setBalance.waitForExistence(timeout: 5))
        XCTAssertTrue(setBalance.isHittable)
        setBalance.tap()
        XCTAssertTrue(app.buttons["account-balance-save"].waitForExistence(timeout: 5))
        app.buttons["Abbrechen"].firstMatch.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.navigationBars["Mastercard"].waitForExistence(timeout: 5))
        let sum = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Summe der Transaktionen'"))
        XCTAssertTrue(sum.firstMatch.waitForExistence(timeout: 4))
    }

    func testHiddenAmountsInAccountList() {
        let app = openAccounts(hidingAmounts: true)
        defer { app.terminate() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'account-detail-'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(rows.count, 6)
        capture("Konten-verdeckt", in: app)
        for row in rows.allElementsBoundByIndex {
            let description = row.label + (row.value as? String ?? "")
            XCTAssertFalse(description.contains("€") || description.contains("$") || description.contains("%"))
        }
        app.buttons["accounts-liquidity-info"].tap()
        XCTAssertTrue(app.staticTexts["Beträge und Anteile sind verborgen."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Anteile am Guthaben"].exists)
    }
}
#endif
