import Foundation
import Observation

/// ⌘Z/⇧⌘Z für Sheets mit gemeinsamem Verlauf (Prüfliste, Detail der
/// Übersicht), unabhängig vom SwiftUI-Fokus.
///
/// Ein Sheet veröffentlicht `focusedSceneValue` nur, solange darin etwas
/// fokussiert ist, und das Hauptfenster darunter ist dann nicht key. In der
/// Prüfliste kam deshalb kein Wert im Menü an: Es hieß nur „Rückgängig
/// machen“, und ⌘Z fiel auf den leeren Undo-Manager des Sheets zurück. Die
/// Sheets melden sich hier an und ab; das Menü nimmt diesen Weg, wenn kein
/// Fokuswert vorliegt. Gehört der App (kein Singleton, AGENTS #5).
@MainActor
@Observable
final class SheetUndoRouting {
    private var openSheets: [UUID: UndoService] = [:]
    /// Reihenfolge des Öffnens: Das zuletzt geöffnete Sheet liegt vorn.
    private var order: [UUID] = []

    nonisolated init() {}

    func sheetAppeared(_ token: UUID, undoService: UndoService) {
        openSheets[token] = undoService
        order.removeAll { $0 == token }
        order.append(token)
    }

    func sheetDisappeared(_ token: UUID) {
        openSheets[token] = nil
        order.removeAll { $0 == token }
    }

    /// Verlauf des vordersten angemeldeten Sheets; `nil` ohne offenes Sheet.
    var actions: TransactionUndoActions? {
        guard let token = order.last, let undoService = openSheets[token] else { return nil }
        return TransactionUndoActions(undoService: undoService)
    }
}
