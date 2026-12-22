@testable import FinanceTracker
import SwiftUI
import Testing

@MainActor
struct RefreshStringTests {
    private let string = RefreshString(minimumDuration: .milliseconds(20), outsideDelay: .milliseconds(20))

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    #if os(iOS)
    @Test("Loslassen über der Schwelle lädt genau einmal")
    func releaseRefreshes() async {
        var loads = 0
        string.scrollPhaseChanged(from: .idle, to: .interacting) {}
        string.track(pull: RefreshString.threshold + 5, reduceMotion: false) { loads += 1 }
        #expect(string.phase == .armed)
        string.scrollPhaseChanged(from: .interacting, to: .decelerating) { loads += 1 }
        await waitUntil { loads > 0 && string.phase == .idle }
        #expect(loads == 1)
        #expect(string.phase == .idle)
        #expect(string.refreshStart == nil)
    }

    @Test("Zurückschieben unter die Schwelle bricht ab")
    func pushingBackCancels() async {
        var loads = 0
        string.scrollPhaseChanged(from: .idle, to: .interacting) {}
        string.track(pull: RefreshString.threshold + 5, reduceMotion: false) { loads += 1 }
        string.track(pull: 10, reduceMotion: false) { loads += 1 }
        string.scrollPhaseChanged(from: .interacting, to: .idle) { loads += 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(string.phase == .idle)
        #expect(loads == 0)
    }
    #else
    @Test("Ein Zug aus dem Stand lädt genau einmal, auch wenn man weiter hält")
    func pullRefreshesOnce() async {
        var loads = 0
        let load: @MainActor () async -> Void = { loads += 1 }
        string.track(.top, .pulled(8), reduceMotion: false, action: load)
        #expect(string.tension > 0 && loads == 0)
        string.track(.pulled(8), .pulled(RefreshString.threshold), reduceMotion: false, action: load)
        await waitUntil { loads > 0 && string.phase == .idle }
        string.track(.pulled(RefreshString.threshold), .pulled(40), reduceMotion: false, action: load)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(loads == 1)
        #expect(string.phase == .idle)
    }

    @Test("Schwung beim Hochscrollen lädt nicht und spannt die Saite nicht")
    func momentumDoesNotRefresh() async {
        var loads = 0
        let load: @MainActor () async -> Void = { loads += 1 }
        let now = Date()
        string.track(.scrolled, .top, now: now, reduceMotion: false, action: load)
        string.track(.top, .pulled(60), now: now.addingTimeInterval(0.02), reduceMotion: false, action: load)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(string.tension == 0 && loads == 0)
        // Kurz stehen lassen, dann ziehen: zählt.
        string.track(.pulled(60), .top, now: now.addingTimeInterval(0.4), reduceMotion: false, action: load)
        string.track(.top, .pulled(60), now: now.addingTimeInterval(1), reduceMotion: false, action: load)
        await waitUntil { loads > 0 }
        #expect(loads == 1)
    }

    @Test("Zurückschieben vor der Schwelle entspannt die Saite")
    func pushingBackRelaxes() {
        string.track(.top, .pulled(10), reduceMotion: false) {}
        string.track(.pulled(10), .top, reduceMotion: false) {}
        #expect(string.tension == 0)
        #expect(string.phase == .idle)
    }
    #endif

    @Test("Bankabruf vom Knopf zeigt dieselbe Welle und endet mit ihm")
    func followsOutsideRefresh() async {
        await string.follow(isRunning: true)
        #expect(string.phase == .refreshing)
        await string.follow(isRunning: false)
        #expect(string.phase == .idle)
    }

    @Test("Ein sofort beendeter Abruf zeigt nichts")
    func shortOutsideRefreshStaysHidden() async {
        let task = Task { await string.follow(isRunning: true) }
        task.cancel()
        await task.value
        #expect(string.phase == .idle)
        await string.follow(isRunning: false)
        #expect(string.phase == .idle)
    }

    @Test("Zieht man selbst, beendet der Bankabruf die Welle nicht vorzeitig")
    func pullKeepsItsOwnRefresh() async {
        var release: CheckedContinuation<Void, Never>?
        let pull = Task { await string.refresh { await withCheckedContinuation { release = $0 } } }
        await waitUntil { release != nil }
        await string.follow(isRunning: true)
        await string.follow(isRunning: false)
        #expect(string.phase == .refreshing)
        release?.resume()
        await pull.value
        #expect(string.phase == .idle)
    }
}
