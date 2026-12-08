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
/// modal, deshalb ohne `isWorkspaceActive`-Bedingung. Der Fokuswert kommt
/// nur an, wenn im Sheet etwas fokussiert ist; sonst greift das Menü über
/// `SheetUndoRouting` auf denselben Verlauf zu.
struct SharedUndoFocusedAction: ViewModifier {
    let undoService: UndoService
    @Environment(SheetUndoRouting.self) private var routing: SheetUndoRouting?
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.transactionUndoActions, TransactionUndoActions(undoService: undoService))
            .onAppear { routing?.sheetAppeared(token, undoService: undoService) }
            .onDisappear { routing?.sheetDisappeared(token) }
    }
}

extension TransactionUndoActions {
    /// Bearbeiten → Widerrufen nach „Nicht anzeigen“ oder „Bestätigen“ in
    /// den wiederkehrenden Vorschlägen; `nil`, solange es keinen Schritt gibt.
    @MainActor
    init?(suggestionUndoOf model: FixkostenModel) {
        guard let step = model.lastSuggestionUndo else { return nil }
        self.init(
            undo: { Task { await model.undoLastSuggestionAction() } },
            redo: {},
            canUndo: true,
            canRedo: false,
            undoName: step.undoName,
            redoName: nil
        )
    }

    /// Vorrangregel für ⌘Z/⇧⌘Z in einem Bereich mit eigenem Schritt
    /// (Wiederkehrend): Solange der Bereich einen eigenen Schritt hat,
    /// widerruft ⌘Z diesen; sonst greift der gemeinsame Verlauf. Der eigene
    /// Schritt kennt kein Wiederholen, deshalb bleibt ⇧⌘Z immer beim
    /// gemeinsamen Verlauf. EIN Wert für den Fokus-Schlüssel, damit nicht
    /// zwei Modifier um `transactionUndoActions` konkurrieren.
    static func resolved(section: Self?, shared: Self?) -> Self? {
        guard let section, section.canUndo else { return shared }
        return TransactionUndoActions(
            undo: section.undo,
            redo: shared?.redo ?? {},
            canUndo: true,
            canRedo: shared?.canRedo ?? false,
            undoName: section.undoName,
            redoName: shared?.canRedo == true ? shared?.redoName : nil
        )
    }
}

/// ⌘R (und ⌘Z über den gemeinsamen Verlauf) für Bereiche ohne Suchfeld wie
/// Übersicht, Analyse, Budgets, Konten, Kategorien, Sammlungen und
/// Wiederkehrend. ⌘F bleibt dort bewusst deaktiviert: Es wird kein
/// `focusSearch` gesetzt, weil es nichts zu fokussieren gibt.
///
/// Nur der vorn liegende Bereich (`isWorkspaceActive`) setzt Werte; ein im
/// Hintergrund eingehängter Bereich (`mountedSectionLimit`) setzt `nil`.
struct SectionFocusedActions: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    let refresh: @MainActor () async -> Void
    var undoService: UndoService?
    /// Eigener Schritt des Bereichs; hat Vorrang vor dem gemeinsamen
    /// Verlauf (siehe `TransactionUndoActions.resolved`).
    var sectionUndo: TransactionUndoActions?

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.refreshActiveScreen, isActive ? RefreshActiveScreenAction {
                Task { await refresh() }
            } : nil)
            .focusedSceneValue(\.transactionUndoActions, isActive ? undoActions : nil)
    }

    private var undoActions: TransactionUndoActions? {
        TransactionUndoActions.resolved(
            section: sectionUndo,
            shared: undoService.map(TransactionUndoActions.init(undoService:))
        )
    }
}
