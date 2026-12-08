import SwiftUI

/// WP22: FocusedValues für die Transaktions-Ansicht, als eigener
/// ViewModifier, damit die View-Expression typ-checkbar bleibt.
struct TransactionFocusedActions: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    @FocusState.Binding var isSearchFocused: Bool
    let quickActions: TransactionQuickActions?
    let undoActions: TransactionUndoActions?
    let model: TransactionsModel

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.focusSearch, isActive ? FocusSearchAction {
                isSearchFocused = true
            } : nil)
            .focusedSceneValue(\.refreshActiveScreen, isActive ? RefreshActiveScreenAction {
                Task { await model.refresh() }
            } : nil)
            .focusedSceneValue(\.transactionQuickActions, isActive ? quickActions : nil)
            .focusedSceneValue(\.transactionUndoActions, isActive ? undoActions : nil)
    }
}

/// Bearbeiten → Widerrufen nach „Nicht anzeigen“ oder „Bestätigen“ in den
/// wiederkehrenden Vorschlägen. Nutzt dieselbe Menü-Anbindung wie die
/// Transaktionen.
struct SuggestionUndoFocusedAction: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    let model: FixkostenModel

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.transactionUndoActions, isActive ? undoActions : nil)
    }

    private var undoActions: TransactionUndoActions? {
        guard let step = model.lastSuggestionUndo else { return nil }
        return TransactionUndoActions(
            undo: { Task { await model.undoLastSuggestionAction() } },
            redo: {},
            canUndo: true,
            canRedo: false,
            undoName: step.undoName,
            redoName: nil
        )
    }
}

extension TransactionUndoActions {
    /// Menü-Anbindung des gemeinsamen Verlaufs (`UndoService`): dieselben
    /// Schritte und Namen, egal aus welchem Bereich ⌘Z kommt.
    @MainActor
    init(undoService: UndoService) {
        self.init(
            undo: { Task { await undoService.undo() } },
            redo: { Task { await undoService.redo() } },
            canUndo: undoService.canUndo,
            canRedo: undoService.canRedo,
            undoName: undoService.undoActionName,
            redoName: undoService.redoActionName
        )
    }
}

/// ⌘Z/⇧⌘Z in Sheets (Detail der Übersicht, Prüfliste): Ein Sheet ist
/// modal und fokussiert, deshalb ohne `isWorkspaceActive`-Bedingung.
struct SharedUndoFocusedAction: ViewModifier {
    let undoService: UndoService

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.transactionUndoActions, TransactionUndoActions(undoService: undoService))
    }
}

/// ⌘R (und ⌘Z über den gemeinsamen Verlauf) für Bereiche ohne Suchfeld wie
/// Übersicht und Analyse. ⌘F bleibt dort bewusst deaktiviert: Es wird kein
/// `focusSearch` gesetzt, weil es nichts zu fokussieren gibt.
struct SectionFocusedActions: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    let refresh: @MainActor () async -> Void
    var undoService: UndoService?

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.refreshActiveScreen, isActive ? RefreshActiveScreenAction {
                Task { await refresh() }
            } : nil)
            .focusedSceneValue(\.transactionUndoActions, isActive ? undoService.map(TransactionUndoActions.init(undoService:)) : nil)
    }
}
