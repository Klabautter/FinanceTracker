#if os(macOS)
import AppKit
import Foundation
import Testing

@testable import FinanceTracker

/// Regressionen aus dem UI-Durchlauf vom 08.12.2026: ⌘Z in der Prüfliste,
/// Bereichswechsel hinter einer offenen Rückfrage, stehen gebliebenes
/// Prüf-Badge.
@MainActor
@Suite("Befehle bei Sheets und Rückfragen")
struct SheetAndDialogCommandTests {
    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    @Test("Offenes Sheet mit gemeinsamem Verlauf liefert ⌘Z samt Schrittnamen, ohne Fokuswert")
    func sheetRoutingProvidesSharedUndo() throws {
        let undoService = UndoService(changeTracker: DataChangeTracker())
        undoService.register(name: "Kategorie", revert: {}, apply: {})
        let routing = SheetUndoRouting()
        #expect(routing.actions == nil)

        let review = UUID()
        routing.sheetAppeared(review, undoService: undoService)
        let actions = try #require(routing.actions)
        #expect(actions.canUndo)
        #expect(actions.undoName == "Kategorie")

        routing.sheetDisappeared(review)
        #expect(routing.actions == nil)
    }

    @Test("⌘Z über das Sheet-Routing nimmt den Schritt wirklich zurück")
    func sheetRoutingUndoRevertsStep() async throws {
        let undoService = UndoService(changeTracker: DataChangeTracker())
        var reverted = false
        undoService.register(name: "Kategorie", revert: { reverted = true }, apply: {})
        let routing = SheetUndoRouting()
        routing.sheetAppeared(UUID(), undoService: undoService)

        try #require(routing.actions).undo()
        // `undo` startet einen Task; warten, bis der Schritt gewandert ist.
        for _ in 0..<50 where undoService.canUndo {
            await Task.yield()
        }
        #expect(reverted)
        #expect(undoService.redoActionName == "Kategorie")
    }

    @Test("Nach dem Schließen eines Sheets gilt das darunter liegende")
    func sheetRoutingFallsBackToEarlierSheet() {
        let first = UndoService(changeTracker: DataChangeTracker())
        first.register(name: "Erster", revert: {}, apply: {})
        let second = UndoService(changeTracker: DataChangeTracker())
        second.register(name: "Zweiter", revert: {}, apply: {})
        let routing = SheetUndoRouting()
        let lower = UUID()
        let upper = UUID()
        routing.sheetAppeared(lower, undoService: first)
        routing.sheetAppeared(upper, undoService: second)
        #expect(routing.actions?.undoName == "Zweiter")
        routing.sheetDisappeared(upper)
        #expect(routing.actions?.undoName == "Erster")
    }

    @Test("Fenster-Befehle sind hinter einer Rückfrage gesperrt, sonst frei")
    func windowCommandsBlockedBehindSheet() {
        #expect(!WindowModality.isPresentingModal(nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        #expect(!WindowModality.isPresentingModal(window))

        var ran = false
        WindowModality.performUnlessModal(in: window) { ran = true }
        #expect(ran)

        // AppKit hängt Sheets nur an sichtbare Fenster: weit außerhalb des
        // Bildschirms zeigen, ohne die App zu aktivieren.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.beginSheet(sheet)
        defer { window.endSheet(sheet) }
        #expect(WindowModality.isPresentingModal(window))
        #expect(WindowModality.isPresentingModal(sheet))

        ran = false
        WindowModality.performUnlessModal(in: window) { ran = true }
        #expect(!ran)
    }

    @Test("Prüfzahl zählt nach einer Änderung neu, auch ohne sichtbare Übersicht")
    func reviewSummaryRefreshesAfterChange() async throws {
        let dependencies = try makeDependencies()
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        let rows = (0..<2).map { index in
            Transaction(
                accountID: account.id,
                source: .manual,
                externalID: "badge-\(index)",
                status: .booked,
                kind: .purchase,
                amount: Money(amount: -Decimal(10 + index), currency: .eur),
                bookedAt: Date(),
                rawDescription: "Kiosk \(index)",
                rawMerchantName: "Kiosk am Platz",
                merchantDisplayName: "Kiosk am Platz"
            )
        }
        try await dependencies.transactionRepository.upsert(rows)
        dependencies.changeTracker.markChanged()

        let model = DashboardModel(dependencies: dependencies)
        await model.refreshReviewSummaryIfStale()
        #expect(model.hasLoadedReviewSummary)
        #expect(model.reviewSummary.uncategorizedCount == 2)

        var categorized = rows[0]
        categorized.categoryID = Category.groceries.id
        try await dependencies.transactionRepository.upsert([categorized])
        dependencies.changeTracker.markChanged()

        await model.refreshReviewSummaryIfStale()
        #expect(model.reviewSummary.uncategorizedCount == 1)
    }
}
#endif
