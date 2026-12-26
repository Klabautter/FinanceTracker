import XCTest
#if os(macOS)
import AppKit
#endif

/// Geteilter Launch-Helper für UI-Tests.
///
/// macOS 26 präsentiert bei direktem Binary-Launch (XCUITest) gelegentlich
/// kein SwiftUI-Fenster (Launch-Race: unsandboxed Debug +
/// ENABLE_DEBUG_DYLIB NO + .defaultLaunchBehavior(.presented) mildern das,
/// eliminieren es aber nicht zu 100 %). Der Helper retryt den Launch
/// definiert einmal, die Pflicht-Assertion „Fenster muss existieren"
/// bleibt bestehen.
enum UITestLaunch {

    /// `Scripts/mac-ui-tests.sh` testet eine Kopie der App unter eigener
    /// Kennung, damit die installierte App weiterlaufen kann.
    static var bundleID: String {
        ProcessInfo.processInfo.environment["FT_UITEST_BUNDLE_ID"] ?? "de.klabautter.FinanceTracker"
    }

    #if os(macOS)
    /// Unter macOS 27 zeigt eine von XCUITest gestartete App kein Fenster.
    /// Das Skript startet sie deshalb über LaunchServices; der Test schreibt
    /// ihm die Startargumente in seinen Temp-Ordner und wartet auf Antwort.
    static var isLaunchedByScript: Bool {
        ProcessInfo.processInfo.environment["FT_UITEST_BUNDLE_ID"] != nil
    }

    @MainActor
    static func application() -> XCUIApplication {
        guard let path = ProcessInfo.processInfo.environment["FT_UITEST_APP"] else {
            return XCUIApplication(bundleIdentifier: bundleID)
        }
        return XCUIApplication(url: URL(fileURLWithPath: path))
    }

    /// Die installierte App (echte Daten) teilt die App-Kennung: nie
    /// beenden, sondern klar abbrechen. Nur Debug-Instanzen beenden.
    @MainActor
    static func quitDebugInstances() {
        func running() -> [NSRunningApplication] {
            NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == bundleID }
        }
        func isInstalled(_ app: NSRunningApplication) -> Bool {
            app.bundleURL?.path.hasPrefix("/Applications/") == true
        }
        if running().contains(where: isInstalled) {
            XCTFail("Die installierte FinanceTracker-App läuft. Bitte zuerst beenden, dann die UI-Tests starten.")
        }
        for app in running() where !isInstalled(app) {
            app.forceTerminate()
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !running().isEmpty {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Zeilen der Seitenleiste wählt unter macOS 27 nur ein echter Klick,
    /// nicht `tap()`.
    @MainActor
    static func selectSidebarItem(_ item: XCUIElement, in app: XCUIApplication) {
        app.activate()
        item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    }

    @MainActor
    private static func launchThroughScript(_ app: XCUIApplication) {
        let isolating = ["-ui-testing-empty", "-ui-testing-error-storage", "-screenshot-demo"]
        var arguments = app.launchArguments
        if !arguments.contains(where: isolating.contains) {
            arguments += ["-screenshot-demo", "YES"]
        }
        arguments += ["-ApplePersistenceIgnoreState", "YES"]
        let folder = FileManager.default.temporaryDirectory
        let answer = folder.appendingPathComponent("ft-ui-launch-\(UUID().uuidString)")
        let request = folder.appendingPathComponent("ft-ui-launch-request")
        try? ([answer.lastPathComponent] + arguments).joined(separator: "\n")
            .write(to: request, atomically: true, encoding: .utf8)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !FileManager.default.fileExists(atPath: answer.path) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: answer.path), "Scripts/mac-ui-tests.sh hat die App nicht gestartet")
        app.activate()
    }
    #endif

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
        #if os(macOS)
        if isLaunchedByScript {
            launchThroughScript(app)
            XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: windowTimeout), "App zeigt kein Fenster")
            return
        }
        #endif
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

#if os(iOS)
@MainActor
extension XCTestCase {
    func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 6))
        element.tap()
    }

    func capture(_ name: String, _ app: XCUIApplication) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
#endif
