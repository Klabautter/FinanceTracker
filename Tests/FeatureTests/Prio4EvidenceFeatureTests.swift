import Foundation
import SwiftData
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif

@testable import FinanceTracker

/// Prio 4 (Mutationsnachweis): Tests, die die Feature-Fixes R1, R2, T1, T3,
/// G2 und G3 dort bewachen, wo sie wirken (Model-Aufruf, Routen-Entscheidung
/// der View, gerenderte Widget-Ansicht), nicht nur deren Helfer.
@MainActor
@Suite("Prio4 Evidence: Features")
struct Prio4EvidenceFeatureTests {
    private struct InjectedFailure: Error {}

    private func makeDependencies() throws -> (SwiftDataStore, AppDependencies) {
        let store = try SwiftDataStore(inMemory: true)
        return (store, AppDependencies.make(container: store.container, baseCurrency: .eur))
    }

    private func replacing(
        _ dependencies: AppDependencies,
        accountRepository: (any AccountRepository)? = nil,
        splitRepository: (any TransactionSplitRepository)? = nil
    ) -> AppDependencies {
        AppDependencies(
            transactionRepository: dependencies.transactionRepository,
            transactionAnnotationRepository: dependencies.transactionAnnotationRepository,
            transactionCollectionRepository: dependencies.transactionCollectionRepository,
            transactionCollectionOverrideRepository: dependencies.transactionCollectionOverrideRepository,
            accountRepository: accountRepository ?? dependencies.accountRepository,
            categoryRepository: dependencies.categoryRepository,
            merchantRepository: dependencies.merchantRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            connectionRepository: dependencies.connectionRepository,
            budgetRepository: dependencies.budgetRepository,
            tagRepository: dependencies.tagRepository,
            transactionSplitRepository: splitRepository ?? dependencies.transactionSplitRepository,
            sharedExpenseShareRepository: dependencies.sharedExpenseShareRepository,
            recurringCommitmentRepository: dependencies.recurringCommitmentRepository,
            transactionAttachmentRepository: dependencies.transactionAttachmentRepository,
            bankProviderFactory: dependencies.bankProviderFactory,
            importProviders: dependencies.importProviders,
            changeTracker: dependencies.changeTracker,
            baseCurrency: dependencies.baseCurrency,
            notificationScheduler: dependencies.notificationScheduler,
            fxRateProvider: dependencies.fxRateProvider
        )
    }

    // MARK: - R1: „Weitere Kategorien“ öffnet die kleineren Kategorien

    @Test("R1: Der Sammelposten der geladenen Analyse öffnet genau die kleineren Kategorien")
    func remainderItemDrillsIntoSmallerCategories() async throws {
        let (store, dependencies) = try makeDependencies()
        _ = store
        let account = Account(name: "Giro", type: .checking, currency: .eur, source: .manual)
        try await dependencies.accountRepository.upsert([account])
        // Zehn Kategorien mit klar abgestufter Ausgabe: Rang 1 … 10.
        let categories = (1...10).map { FinanceTracker.Category(name: "Kategorie \($0)", systemIconName: "tag") }
        try await dependencies.categoryRepository.upsert(categories)
        let transactions = categories.enumerated().map { index, category in
            Transaction(
                accountID: account.id,
                source: .manual,
                status: .booked,
                kind: .purchase,
                amount: Money(amount: Decimal(-(110 - index * 10)), currency: .eur),
                bookedAt: Date(),
                rawDescription: "R1 \(index)",
                categoryID: category.id
            )
        }
        try await dependencies.transactionRepository.upsert(transactions)

        let model = AnalyticsModel(dependencies: dependencies)
        await model.load()

        let items = model.categoryPieItems
        #expect(items.count == 9)
        let remainder = try #require(items.last)
        #expect(remainder.isRemainder)
        #expect(remainder.categoryID == nil)
        // Die beiden kleinsten Kategorien, in Ranglistenfolge.
        #expect(model.drilldownCategoryIDs(for: remainder) == [categories[8].id, categories[9].id])
        // Ein normaler Eintrag öffnet nur sich selbst.
        let top = try #require(items.first)
        #expect(model.drilldownCategoryIDs(for: top) == [categories[0].id])
    }

    // MARK: - R2: Fremde Routen bleiben liegen

    /// Nur im Test, nur auf dem Main Thread benutzt.
    private final class RouteBox: @unchecked Sendable {
        var route: PaletteRoute?
        init(_ route: PaletteRoute?) { self.route = route }
        var binding: Binding<PaletteRoute?> {
            Binding(get: { self.route }, set: { self.route = $0 })
        }
    }

    @Test("R2: Kategorie-, Konto-, Abschnitts- und Einstellungsrouten bleiben in der Bindung")
    func foreignRoutesStayInBinding() {
        let foreign: [PaletteRoute] = [
            .category(UUID()), .account(UUID()), .section(.analytics), .settings
        ]
        for route in foreign {
            let box = RouteBox(route)
            #expect(TransactionsView.takeOwnedRoute(from: box.binding) == nil)
            #expect(box.route == route)
        }
    }

    @Test("R2: Eigene Routen werden genau einmal konsumiert")
    func ownRoutesAreConsumed() {
        let id = UUID()
        let box = RouteBox(.transaction(id))
        #expect(TransactionsView.takeOwnedRoute(from: box.binding) == .transaction(id))
        #expect(box.route == nil)
        #expect(TransactionsView.takeOwnedRoute(from: box.binding) == nil)

        let review = RouteBox(.reviewQueue)
        #expect(TransactionsView.takeOwnedRoute(from: review.binding) == .reviewQueue)
        #expect(review.route == nil)
    }

    // MARK: - T1: Veralteter Dashboard-Lauf überschreibt den neueren Monat nicht

    /// Hält den ERSTEN Aufruf fest, bis der Test ihn freigibt; alle weiteren
    /// laufen durch. Kein Timing: Der Test wartet auf „blockiert“.
    private actor FirstCallGate {
        private var calls = 0
        private var released = false
        private var blocked: CheckedContinuation<Void, Never>?
        private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            calls += 1
            guard calls == 1, !released else { return }
            for waiter in arrivalWaiters { waiter.resume() }
            arrivalWaiters = []
            await withCheckedContinuation { blocked = $0 }
        }

        func waitUntilBlocked() async {
            guard calls == 0 else { return }
            await withCheckedContinuation { arrivalWaiters.append($0) }
        }

        func release() {
            released = true
            blocked?.resume()
            blocked = nil
        }

        var callCount: Int { calls }
    }

    private struct GatedAccountRepository: AccountRepository {
        let base: any AccountRepository
        let gate: FirstCallGate

        func accounts() async throws -> [Account] {
            await gate.enter()
            return try await base.accounts()
        }
        func account(id: UUID) async throws -> Account? { try await base.account(id: id) }
        func account(providerAccountID: String, connectionID: UUID) async throws -> Account? {
            try await base.account(providerAccountID: providerAccountID, connectionID: connectionID)
        }
        func upsert(_ accounts: [Account]) async throws { try await base.upsert(accounts) }
        func deleteAll() async throws { try await base.deleteAll() }
        func deleteAccountWithTransactions(id: UUID) async throws { try await base.deleteAccountWithTransactions(id: id) }
        func deleteAllDemoAccounts() async throws { try await base.deleteAllDemoAccounts() }
        func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws {
            try await base.saveReportedBalance(balance, accountID: accountID)
        }
    }

    @Test("T1: Ein Monatswechsel während der Bestandsabfrage gewinnt gegen den älteren Lauf")
    func staleDashboardLoadDoesNotOverwriteNewerMonth() async throws {
        let (store, base) = try makeDependencies()
        _ = store
        let calendar = Calendar.current
        let account = Account(
            name: "Giro", type: .checking, currency: .eur, source: .manual,
            openingBalance: 1_000,
            openingBalanceDate: calendar.date(byAdding: .year, value: -1, to: Date())
        )
        try await base.accountRepository.upsert([account])
        try await base.transactionRepository.upsert([
            Transaction(
                accountID: account.id, source: .manual, status: .booked, kind: .purchase,
                amount: Money(amount: -40, currency: .eur), bookedAt: Date(), rawDescription: "T1"
            )
        ])
        let gate = FirstCallGate()
        let dependencies = replacing(base, accountRepository: GatedAccountRepository(base: base.accountRepository, gate: gate))
        let model = DashboardModel(dependencies: dependencies)

        // Lauf 1 (laufender Monat) zeigt die Monatsansicht und hängt dann in
        // der Bestandsabfrage (Kontostände) fest.
        let firstLoad = Task { await model.load() }
        await gate.waitUntilBlocked()
        #expect(model.loadState == .loaded)
        #expect(model.monthOffset == 0)

        // Lauf 2 (Vormonat) läuft vollständig durch, während Lauf 1 hängt.
        await model.showPreviousMonth()
        #expect(model.monthOffset == -1)
        #expect(model.loadState == .loaded)
        #expect(model.liquidity == nil)
        let previousMonthInterval = try #require(model.dashboardInterval)

        // Jetzt erst darf Lauf 1 weiterlaufen. Er darf nichts mehr schreiben.
        await gate.release()
        await firstLoad.value

        #expect(await gate.callCount >= 2)
        #expect(model.monthOffset == -1)
        #expect(model.loadState == .loaded)
        #expect(model.liquidity == nil)
        #expect(model.runway == nil)
        #expect(model.dashboardInterval == previousMonthInterval)

        // Gegenprobe: Der laufende Monat liefert mit denselben Daten einen
        // Gesamtstand. Ohne den Schutz hätte Lauf 1 ihn oben geschrieben.
        await model.showCurrentMonth()
        #expect(model.liquidity != nil)
    }

    // MARK: - T3: Ladefehler im Split-Editor ist ein Ladezustand

    private struct SplitReadFailingRepository: TransactionSplitRepository {
        let base: any TransactionSplitRepository

        func allSplitLines() async throws -> [TransactionSplitLine] { try await base.allSplitLines() }
        func deleteAll() async throws { try await base.deleteAll() }
        func splitLines(parentTransactionID: UUID) async throws -> [TransactionSplitLine] {
            throw InjectedFailure()
        }
        func splitLines(parentTransactionIDs: Set<UUID>) async throws -> [TransactionSplitLine] {
            try await base.splitLines(parentTransactionIDs: parentTransactionIDs)
        }
        func upsert(_ lines: [TransactionSplitLine]) async throws { try await base.upsert(lines) }
        func replaceAll(parentTransactionID: UUID, with lines: [TransactionSplitLine]) async throws {
            try await base.replaceAll(parentTransactionID: parentTransactionID, with: lines)
        }
        func deleteAll(parentTransactionID: UUID) async throws {
            try await base.deleteAll(parentTransactionID: parentTransactionID)
        }
    }

    @Test("T3: Scheitert das Lesen der Splitzeilen, ist das loadState .failed und keine Eingabemeldung")
    func splitLoadFailureIsLoadState() async throws {
        let (store, base) = try makeDependencies()
        _ = store
        let dependencies = replacing(base, splitRepository: SplitReadFailingRepository(base: base.transactionSplitRepository))
        let parent = Transaction(
            accountID: UUID(), source: .manual, status: .booked, kind: .purchase,
            amount: Money(amount: -60, currency: .eur), bookedAt: Date(), rawDescription: "T3"
        )
        let model = TransactionSplitEditorModel(parent: parent, dependencies: dependencies)

        await model.load()

        #expect(model.loadState.failureMessage != nil)
        #expect(model.validationMessage == nil)
        #expect(model.actionError == nil)
        #expect(model.isLoading == false)
        #expect(model.lines.isEmpty)
        #expect(model.canSave == false)
    }

    // MARK: - G2/G3: Gerenderte Widget-Ansichten

    #if os(macOS)
    private func budgetLine(_ name: String, spent: Decimal, limit: Decimal) -> WidgetSnapshot.BudgetLine {
        WidgetSnapshot.BudgetLine(id: UUID(), name: name, systemIconName: "cart", spent: spent, limit: limit, currency: "EUR")
    }

    private func widgetSnapshot(budgets: [WidgetSnapshot.BudgetLine], available: Decimal? = nil) -> WidgetSnapshot {
        WidgetSnapshot(
            updatedAt: Date(),
            currency: "EUR",
            monthSpending: 100,
            availableUntilMonthEnd: available,
            budgets: budgets,
            hidesAmounts: false
        )
    }

    /// Der vollständige Wertebaum eines View-Bodys als Text (wie `dump`),
    /// inklusive der Accessibility-Modifier und ihrer Werte. Ein unsichtbar
    /// gehostetes `NSHostingView` liefert ohne AX-Client keinen
    /// Accessibility-Baum; der Body selbst trägt die Werte aber.
    private func dumped<Content: View>(_ view: Content) -> String {
        var output = ""
        dump(view.body, to: &output)
        return output
    }

    @Test("G2: Die Budgetzeile trägt „überschritten“ im VoiceOver-Wert ihres Bodys")
    func budgetWidgetRowAnnouncesOverBudget() {
        let over = budgetLine("G2-Over", spent: 120, limit: 100)
        let within = budgetLine("G2-Within", spent: 40, limit: 100)
        let marker = String(localized: "überschritten")
        let overValue = WidgetFormatting.budgetAccessibilityValue(over, hidden: false)
        #expect(overValue.contains(marker))

        let overBody = dumped(WidgetBudgetRow(line: over, hidesAmounts: false))
        #expect(overBody.contains(overValue))
        #expect(overBody.contains("G2-Over"))
        #expect(!dumped(WidgetBudgetRow(line: within, hidesAmounts: false)).contains(marker))
        // Verborgene Beträge: Überschreitung bleibt hörbar.
        let hiddenValue = WidgetFormatting.budgetAccessibilityValue(over, hidden: true)
        #expect(dumped(WidgetBudgetRow(line: over, hidesAmounts: true)).contains(hiddenValue))
    }

    @Test("G2: Das Budget-Widget baut seine Zeilen aus WidgetBudgetRow")
    func budgetWidgetUsesRowView() {
        let content = BudgetsWidgetContent(snapshot: widgetSnapshot(budgets: [budgetLine("G2", spent: 1, limit: 2)]))
        #expect(String(reflecting: type(of: content.body)).contains("WidgetBudgetRow"))
    }

    /// Rendert die Ansicht in Hell und liefert alle Pixel als sRGB-Hex.
    private func renderedPixels<Content: View>(of view: Content, size: CGSize) throws -> [UInt32] {
        var image: CGImage?
        let appearance = try #require(NSAppearance(named: .aqua))
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .light))
            renderer.scale = 2
            image = renderer.cgImage
        }
        let cgImage = try #require(image)
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: bytes.count, by: 4).compactMap { index in
            guard bytes[index + 3] == 255 else { return nil }
            return UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2])
        }
    }

    private func isClose(_ lhs: UInt32, _ rhs: UInt32, tolerance: Int = 6) -> Bool {
        let shifts: [UInt32] = [16, 8, 0]
        return shifts.allSatisfy { shift in
            abs(Int((lhs >> shift) & 0xFF) - Int((rhs >> shift) & 0xFF)) <= tolerance
        }
    }

    private func dominantColor(of pixels: [UInt32]) -> UInt32? {
        Dictionary(grouping: pixels, by: { $0 }).max { $0.value.count < $1.value.count }?.key
    }

    @Test("G3: Der Fortschrittsbalken malt mit der kontrastgeprüften Widget-Palette")
    func progressBarUsesWidgetPalette() throws {
        let cases: [(fraction: Double, expected: WidgetPalette.Pair)] = [
            (1.2, WidgetPalette.criticalValues),
            (0.9, WidgetPalette.warningValues),
            (0.5, WidgetPalette.positiveValues)
        ]
        for testCase in cases {
            // Nur der gefüllte Teil: Breite = Anteil, die Spur bleibt draußen.
            let pixels = try renderedPixels(
                of: WidgetProgressBar(fraction: testCase.fraction),
                size: CGSize(width: 200, height: 5)
            )
            let fill = try #require(dominantColor(of: pixels))
            #expect(
                isClose(fill, testCase.expected.light),
                "Balken bei \(testCase.fraction): \(String(fill, radix: 16)) statt \(String(testCase.expected.light, radix: 16))"
            )
        }
    }

    @Test("G3: Ein negativer verfügbarer Betrag erscheint in der kritischen Widget-Farbe")
    func negativeAvailableUsesCriticalPalette() throws {
        let negative = try renderedPixels(
            of: AvailableWidgetContent(snapshot: widgetSnapshot(budgets: [], available: -250)),
            size: CGSize(width: 170, height: 170)
        )
        #expect(negative.contains { isClose($0, WidgetPalette.criticalValues.light) })
        let positive = try renderedPixels(
            of: AvailableWidgetContent(snapshot: widgetSnapshot(budgets: [], available: 250)),
            size: CGSize(width: 170, height: 170)
        )
        #expect(!positive.contains { isClose($0, WidgetPalette.criticalValues.light) })
    }
    #endif
}
