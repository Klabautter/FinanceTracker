import XCTest

/// Geteilter Launch-Helper für UI-Tests.
///
/// macOS 26 präsentiert bei direktem Binary-Launch (XCUITest) gelegentlich
/// kein SwiftUI-Fenster (Launch-Race: unsandboxed Debug +
/// ENABLE_DEBUG_DYLIB NO + .defaultLaunchBehavior(.presented) mildern das,
/// eliminieren es aber nicht zu 100 %). Der Helper retryt den Launch
/// definiert einmal, die Pflicht-Assertion „Fenster muss existieren"
/// bleibt bestehen.
enum UITestLaunch {

    /// AppKit liest Startargumente paarweise (`-Schlüssel Wert`). Ein
    /// Schalter ohne Wert nimmt den nächsten Schalter als seinen Wert; bleibt
    /// dadurch am Ende ein Wert allein stehen (auch aus den Argumenten, die
    /// XCUITest selbst anhängt), hält AppKit ihn für eine zu öffnende Datei
    /// und SwiftUI präsentiert kein Startfenster. Jeder wertlose Schalter
    /// bekommt deshalb den Wert `YES`; die App prüft Schalter nur per
    /// `contains`, ihr Verhalten ändert sich nicht.
    static func pairedArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            result.append(token)
            if token.hasPrefix("-") {
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                    result.append(arguments[index + 1])
                    index += 1
                } else {
                    result.append("YES")
                }
            }
            index += 1
        }
        return result
    }

    @MainActor
    static func launchAndAwaitWindow(
        _ app: XCUIApplication,
        windowTimeout: TimeInterval = 15
    ) {
        // Jeder UI-Test-Start ist markiert: Die App ruft dann keine
        // Bankdaten von selbst ab (Live-Store bleibt lesend).
        // Die Tests suchen deutsche Beschriftungen: Sprache fest vorgeben,
        // unabhängig von der Systemsprache des Rechners.
        if !app.launchArguments.contains("-AppleLanguages") {
            app.launchArguments += ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"]
        }
        if !app.launchArguments.contains("-ui-testing") {
            app.launchArguments.append("-ui-testing")
        }
        app.launchArguments = pairedArguments(app.launchArguments)
        app.launch()
        _ = app.windows.firstMatch.waitForExistence(timeout: windowTimeout)
        if !app.windows.firstMatch.exists {
            // Definierter Retry: sauber beenden und erneut starten.
            app.terminate()
            app.launch()
            _ = app.windows.firstMatch.waitForExistence(timeout: windowTimeout)
        }
        XCTAssertTrue(
            app.windows.firstMatch.exists,
            "App-Fenster sollte nach Launch (inkl. Retry) präsentiert sein"
        )
    }
}