import AppKit
import SwiftUI

// MARK: - Focused Actions (WP22)

/// Öffnet die Command Palette (⌘K), gesetzt vom aktiven Root-Screen.
struct OpenCommandPaletteAction {
    let open: () -> Void
}

/// Das aktive Hauptfenster besitzt die Dateiauswahl und die Importvorschau.
struct OpenStatementAction {
    let open: () -> Void
}

/// Öffnet die Prüfliste aus dem fokussierten Fenster.
struct OpenReviewQueueAction {
    let open: () -> Void
}

/// Aktualisiert den fokussierten Screen (⌘R).
struct RefreshActiveScreenAction {
    let refresh: () -> Void
}

/// Ruft alle verbundenen Banken ab (⇧⌘R).
struct SyncAllBanksAction {
    let sync: () -> Void
}

/// Fokussiert die Suche im fokussierten Screen (⌘F).
struct FocusSearchAction {
    let focus: () -> Void
}

/// Transaktions-Aktionen (nur aktiv bei aktiver Auswahl und ohne
/// Texteingabe-Fokus, §161).
struct TransactionQuickActions {
    let toggleReviewed: () -> Void
    let selectAll: () -> Void
    let clearSelection: () -> Void
}

/// Transaktions-Undo (Roadmap #26, P1, AGENTS #31): EIN deterministischer
/// Stack im `UndoService` von `AppDependencies` (await-bar, unit-testbar),
/// gemeinsam für Transaktionsliste, Detail-Sheet der Übersicht und
/// Prüfliste. Die Bereiche liefern die Aktionen als FocusedValue; das Menü
/// ruft nur auf (keine Logik hier).
struct TransactionUndoActions {
    let undo: () -> Void
    let redo: () -> Void
    let canUndo: Bool
    let canRedo: Bool
    let undoName: String?
    let redoName: String?
}

/// Wechselt den Sidebar-Bereich (⌘1…⌘9), gesetzt vom macOS-Root.
struct SelectSectionAction {
    let select: (AppSection) -> Void
}

extension FocusedValues {
    @Entry var openCommandPalette: OpenCommandPaletteAction?
    @Entry var openStatement: OpenStatementAction?
    @Entry var openReviewQueue: OpenReviewQueueAction?
    @Entry var refreshActiveScreen: RefreshActiveScreenAction?
    @Entry var syncAllBanks: SyncAllBanksAction?
    @Entry var focusSearch: FocusSearchAction?
    @Entry var transactionQuickActions: TransactionQuickActions?
    @Entry var transactionUndoActions: TransactionUndoActions?
    @Entry var selectSection: SelectSectionAction?
}

// MARK: - Commands

/// Transaktionsaktionen verwenden bewusst keine Text-Shortcuts (außer
/// Undo/Redo) und sind nur im fokussierten Screen aktiv.
struct FinanceCommands: Commands {
    @FocusedValue(\.openStatement) private var openStatement: OpenStatementAction?
    @FocusedValue(\.openCommandPalette) private var openCommandPalette: OpenCommandPaletteAction?
    @FocusedValue(\.openReviewQueue) private var openReviewQueue: OpenReviewQueueAction?
    @FocusedValue(\.refreshActiveScreen) private var refreshActiveScreen: RefreshActiveScreenAction?
    @FocusedValue(\.focusSearch) private var focusSearch: FocusSearchAction?
    @FocusedValue(\.syncAllBanks) private var syncAllBanks: SyncAllBanksAction?
    @FocusedValue(\.transactionQuickActions) private var quickActions: TransactionQuickActions?
    @FocusedValue(\.transactionUndoActions) private var undoActions: TransactionUndoActions?
    @FocusedValue(\.selectSection) private var selectSection: SelectSectionAction?
    @Bindable var updateChecker: UpdateChecker
    let sheetUndoRouting: SheetUndoRouting

    /// Fokuswert des Bereichs oder Sheets; ohne ihn der Verlauf eines
    /// offenen Sheets (Prüfliste, Detail), siehe `SheetUndoRouting`.
    private var effectiveUndoActions: TransactionUndoActions? {
        undoActions ?? sheetUndoRouting.actions
    }

    var body: some Commands {
        // App-Menü: Updates über Sparkle.
        CommandGroup(after: .appInfo) {
            Button("Nach Updates suchen …") {
                updateChecker.checkForUpdates()
            }
            .disabled(!updateChecker.canCheck)
            Toggle("Automatisch nach Updates suchen", isOn: $updateChecker.checksAutomatically)
                .disabled(!updateChecker.isActive)
        }

        // ⌘1…⌘9 in Sidebar-Reihenfolge (macOS-Konvention bei fester Seitenleiste).
        CommandMenu("Gehe zu") {
            ForEach(Array(AppSection.shortcutSections.enumerated()), id: \.element) { index, section in
                Button(section.title) {
                    selectSection?.select(section)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .disabled(selectSection == nil)
            }
        }

        CommandGroup(after: .newItem) {
            Button("Kontoauszug öffnen …") {
                openStatement?.open()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(openStatement == nil)
            Divider()
            Button("Befehlspalette öffnen") {
                openCommandPalette?.open()
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(openCommandPalette == nil)

            Button("Prüfliste öffnen") {
                openReviewQueue?.open()
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(openReviewQueue == nil)

            Button("Aktuellen Bereich aktualisieren") {
                refreshActiveScreen?.refresh()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(refreshActiveScreen == nil)

            Button("Alle Banken aktualisieren") {
                syncAllBanks?.sync()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(syncAllBanks == nil)

            Button("Suchen") {
                focusSearch?.focus()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(focusSearch == nil)
        }

        CommandGroup(after: .textEditing) {
            Button("Alle sichtbaren Transaktionen auswählen") {
                quickActions?.selectAll()
            }
            .disabled(quickActions == nil)

            Button("Transaktionsauswahl aufheben") {
                quickActions?.clearSelection()
            }
            .disabled(quickActions == nil)

            Button("Prüfstatus der Auswahl umschalten") {
                quickActions?.toggleReviewed()
            }
            .disabled(quickActions == nil)
        }

        CommandGroup(replacing: .undoRedo) {
            // Im Textfeld gilt das Rückgängig des Textfelds (Tippfehler),
            // sonst das der Transaktionsliste; ohne beides der Standardweg
            // über die Responder-Kette (Formulare, Sheets).
            Button(Self.isEditingText ? String(localized: "Rückgängig machen") : undoTitle) {
                if !Self.isEditingText, let undoActions = effectiveUndoActions, undoActions.canUndo {
                    undoActions.undo()
                } else {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                }
            }
            .keyboardShortcut("z", modifiers: .command)

            Button(Self.isEditingText ? String(localized: "Wiederholen") : redoTitle) {
                if !Self.isEditingText, let undoActions = effectiveUndoActions, undoActions.canRedo {
                    undoActions.redo()
                } else {
                    NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }

    /// Ein Textfeld hat den Fokus (Feld-Editor ist Erster Antwortgeber).
    @MainActor private static var isEditingText: Bool {
        NSApp.keyWindow?.firstResponder is NSTextView
    }

    private var undoTitle: String {
        if let name = effectiveUndoActions?.undoName {
            String(localized: "„\(name)“ rückgängig machen")
        } else {
            String(localized: "Rückgängig machen")
        }
    }

    private var redoTitle: String {
        if let name = effectiveUndoActions?.redoName {
            String(localized: "„\(name)“ wiederholen")
        } else {
            String(localized: "Wiederholen")
        }
    }
}
