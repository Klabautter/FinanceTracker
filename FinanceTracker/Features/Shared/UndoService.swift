import Foundation

/// Zugriff auf den gemeinsamen Verlauf (Roadmap 7.4, `DependencyCapabilities`).
protocol HasUndoService: Sendable { var undoService: UndoService { get } }

/// EIN Rückgängig-Verlauf für alle Bearbeitungen von Buchungen (AGENTS #31):
/// Transaktionsliste, Detail-Sheet der Übersicht und Prüfliste legen ihre
/// Schritte hier ab. Gehört `AppDependencies` (kein Singleton, AGENTS #5),
/// überlebt deshalb das Aushängen eines Bereichs (`MountedSection`) und das
/// Schließen eines Sheets; ⌘Z/⇧⌘Z und die Namen im Bearbeiten-Menü kommen
/// aus derselben Quelle.
///
/// Deterministischer Stack (await-bar, unit-testbar): Ein neuer Schritt
/// leert „Wiederholen“, Rückgängig verschiebt die Spitze auf den
/// Wiederholen-Stack und umgekehrt.
@MainActor
@Observable
final class UndoService {
    struct Step {
        let name: String
        /// Das Model, das den Schritt angelegt hat. Der Schritt hält es fest,
        /// damit seine (schwach gebundenen) Closures auch dann noch wirken,
        /// wenn die View dazu längst geschlossen ist.
        let owner: AnyObject?
        let revert: @MainActor () async -> Void
        let apply: @MainActor () async -> Void
    }

    private var undoStack: [Step] = []
    private var redoStack: [Step] = []
    private let changeTracker: DataChangeTracker
    /// Obergrenze, weil jeder Schritt sein Model festhält.
    private let limit: Int

    /// Darf abseits des MainActors entstehen (wie `DataChangeTracker`).
    nonisolated init(changeTracker: DataChangeTracker, limit: Int = 100) {
        self.changeTracker = changeTracker
        self.limit = max(1, limit)
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// Namen für Menü-/A11y-Labels („„Kategorie“ rückgängig machen“).
    var undoActionName: String? { undoStack.last?.name }
    var redoActionName: String? { redoStack.last?.name }

    /// Prüft den obersten Schritt, ohne ihn zu entnehmen oder den Verlauf zu kopieren.
    func canUndo(for owner: AnyObject) -> Bool {
        undoStack.last?.owner === owner
    }

    func register(
        name: String,
        owner: AnyObject? = nil,
        revert: @escaping @MainActor () async -> Void,
        apply: @escaping @MainActor () async -> Void
    ) {
        undoStack.append(Step(name: name, owner: owner, revert: revert, apply: apply))
        if undoStack.count > limit {
            undoStack.removeFirst(undoStack.count - limit)
        }
        redoStack.removeAll()
    }

    /// Verwirft den gesamten Verlauf. Nötig, wenn Buchungen en bloc
    /// verschwinden oder ersetzt werden (alle Daten löschen, Backup
    /// wiederherstellen, Konto samt Buchungen löschen, Import zurücknehmen):
    /// Ein alter Schritt schriebe sonst gelöschte Buchungen zurück oder
    /// überschriebe den wiederhergestellten Stand.
    func removeAll() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    func undo() async {
        guard let step = undoStack.popLast() else { return }
        await perform(step.revert)
        redoStack.append(step)
    }

    func redo() async {
        guard let step = redoStack.popLast() else { return }
        await perform(step.apply)
        undoStack.append(step)
    }

    /// Nach jedem Rückgängig/Wiederholen gilt eine neue Datenrevision, damit
    /// Übersicht, Analyse und Budgets nachladen. Meldet der Schritt die
    /// Änderung schon selbst (z. B. die Liste, die ihre Zeile direkt
    /// nachzieht), wird nicht doppelt gezählt; sonst lüde die Liste wegen
    /// einer fremden Revision unnötig komplett neu.
    private func perform(_ action: @MainActor () async -> Void) async {
        let revisionBefore = changeTracker.revision
        await action()
        if changeTracker.revision == revisionBefore {
            changeTracker.markChanged()
        }
    }
}
