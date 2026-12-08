#if os(macOS)
import Foundation
import Testing

@testable import FinanceTracker

/// Prio 5: ⌘R und ⌘Z in allen Bereichen des Hauptfensters. Getestet wird
/// die Vorrangregel zwischen dem eigenen Schritt eines Bereichs
/// (Wiederkehrend: Vorschlag bestätigt/ausgeblendet) und dem gemeinsamen
/// Verlauf sowie die Sichtbarkeitsregel der eingehängten Bereiche.
@MainActor
@Suite("Prio5SectionCommands")
struct Prio5SectionCommandsTests {
    private final class Log { var entries: [String] = [] }

    private func ownStep(_ log: Log, name: String = "Vorschlag bestätigen") -> TransactionUndoActions {
        TransactionUndoActions(
            undo: { log.entries.append("own undo") },
            redo: {},
            canUndo: true,
            canRedo: false,
            undoName: name,
            redoName: nil
        )
    }

    private func shared(_ log: Log, canUndo: Bool = true, canRedo: Bool = true) -> TransactionUndoActions {
        TransactionUndoActions(
            undo: { log.entries.append("shared undo") },
            redo: { log.entries.append("shared redo") },
            canUndo: canUndo,
            canRedo: canRedo,
            undoName: canUndo ? "Kategorie" : nil,
            redoName: canRedo ? "Notiz" : nil
        )
    }

    @Test("Ohne eigenen Schritt gilt der gemeinsame Verlauf unverändert")
    func sharedWithoutOwnStep() {
        let log = Log()
        let resolved = TransactionUndoActions.resolved(section: nil, shared: shared(log))
        #expect(resolved?.undoName == "Kategorie")
        #expect(resolved?.redoName == "Notiz")
        resolved?.undo()
        resolved?.redo()
        #expect(log.entries == ["shared undo", "shared redo"])
    }

    @Test("Eigener Schritt hat Vorrang für ⌘Z, ⇧⌘Z bleibt beim gemeinsamen Verlauf")
    func ownStepFirst() {
        let log = Log()
        let resolved = TransactionUndoActions.resolved(section: ownStep(log), shared: shared(log))
        #expect(resolved?.canUndo == true)
        #expect(resolved?.undoName == "Vorschlag bestätigen")
        #expect(resolved?.canRedo == true)
        #expect(resolved?.redoName == "Notiz")
        resolved?.undo()
        resolved?.redo()
        #expect(log.entries == ["own undo", "shared redo"])
    }

    @Test("Eigener Schritt ohne gemeinsamen Verlauf: kein Wiederholen")
    func ownStepWithoutShared() {
        let log = Log()
        let resolved = TransactionUndoActions.resolved(section: ownStep(log), shared: nil)
        #expect(resolved?.undoName == "Vorschlag bestätigen")
        #expect(resolved?.canRedo == false)
        #expect(resolved?.redoName == nil)
    }

    @Test("Leerer gemeinsamer Verlauf zeigt keinen Wiederholen-Namen neben dem eigenen Schritt")
    func ownStepWithEmptyShared() {
        let log = Log()
        let resolved = TransactionUndoActions.resolved(
            section: ownStep(log),
            shared: shared(log, canUndo: false, canRedo: false)
        )
        #expect(resolved?.canUndo == true)
        #expect(resolved?.canRedo == false)
        #expect(resolved?.redoName == nil)
    }

    @Test("Ein eigener Wert ohne Schritt verdrängt den gemeinsamen Verlauf nicht")
    func ownValueWithoutStepFallsBack() {
        let log = Log()
        let idle = TransactionUndoActions(undo: {}, redo: {}, canUndo: false, canRedo: false, undoName: nil, redoName: nil)
        let resolved = TransactionUndoActions.resolved(section: idle, shared: shared(log))
        #expect(resolved?.undoName == "Kategorie")
    }

    @Test("Gemeinsamer Verlauf liefert Namen und Zustand an die Menü-Anbindung")
    func sharedHistoryBinding() async {
        let service = UndoService(changeTracker: DataChangeTracker())
        #expect(TransactionUndoActions(undoService: service).canUndo == false)
        service.register(name: "Kategorie", revert: {}, apply: {})
        let actions = TransactionUndoActions(undoService: service)
        #expect(actions.canUndo)
        #expect(actions.undoName == "Kategorie")
        let withOwn = TransactionUndoActions.resolved(section: ownStep(Log()), shared: actions)
        #expect(withOwn?.undoName == "Vorschlag bestätigen")
        // Nach dem eigenen Schritt greift wieder der gemeinsame Verlauf.
        let afterOwn = TransactionUndoActions.resolved(section: nil, shared: actions)
        #expect(afterOwn?.undoName == "Kategorie")
    }

    @Test("Nur der ausgewählte Bereich ist aktiv; eingehängte Hintergrundbereiche nicht")
    func onlySelectedSectionIsActive() {
        var navigation = AppSectionNavigationState()
        for section in [AppSection.budgets, .recurring, .categories] {
            navigation.select(section)
        }
        #expect(navigation.mountedSections.count == AppSectionNavigationState.mountedSectionLimit)
        let active = navigation.mountedSections.filter { navigation.selection == $0 }
        #expect(active == [.categories])
        #expect(navigation.mountedSections.contains(.recurring))
    }
}
#endif
