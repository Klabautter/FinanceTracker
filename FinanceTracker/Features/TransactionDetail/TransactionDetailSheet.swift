import SwiftUI

/// Präsentiert die kanonische `TransactionDetailView` in Kontexten ohne
/// vorhandenes `TransactionsModel` (z. B. Dashboard-Sheet). Rückgängig
/// läuft über den gemeinsamen `UndoService`, nicht über dieses Model.
struct TransactionDetailSheet: View {
    let transactionID: Transaction.ID
    let dependencies: AppDependencies

    @Environment(\.dismiss) private var dismiss
    @State private var model: TransactionsModel

    init(transactionID: Transaction.ID, dependencies: AppDependencies) {
        self.transactionID = transactionID
        self.dependencies = dependencies
        _model = State(initialValue: TransactionsModel(dependencies: dependencies))
    }

    var body: some View {
        Group {
        #if os(macOS)
        // Kein NavigationStack im Sheet: unter macOS 26 zentriert der
        // Stack-Chrome den Inhalt und reserviert große Leerräume. Eigenes
        // Header-Layout + top-alignierter Inhalt stattdessen.
        VStack(spacing: 0) {
            HStack {
                SheetHeader(title: String(localized: "Transaktionsdetails"))
                Button("Fertig") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, AppSpacing.xl)
            .padding(.top, AppSpacing.l)
            .padding(.bottom, AppSpacing.s)
            sheetContent
        }
        .background(AppPalette.canvas)
        #else
        NavigationStack {
            sheetContent
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Fertig") { dismiss() }
                    }
                }
        }
        #endif
        }
        // Erstladen und Nachladen bei fremden Änderungen (⌘Z eines Schritts
        // aus einem anderen Bereich, Bankabruf); eigene Edits sind aktuell.
        .task(id: DetailReloadKey(transactionID: transactionID, revision: model.dataRevision)) {
            await model.reloadDetailIfNeeded(transactionID: transactionID)
        }
        .manualTransactionPresenter(model, dependencies: dependencies)
        #if os(macOS)
        // Die Änderungen dieses Sheets landen im gemeinsamen Verlauf; ⌘Z
        // wirkt hier und nach dem Schließen weiter (AGENTS #31).
        .modifier(SharedUndoFocusedAction(undoService: dependencies.undoService))
        #endif
    }

    private struct DetailReloadKey: Hashable {
        let transactionID: Transaction.ID
        let revision: Int
    }

    /// AGENTS #37: Zustand über `ScreenState`. Ohne Buchung bei geladenem
    /// Model (gelöscht) gibt es einen echten Leerzustand statt eines
    /// endlosen Spinners.
    @ViewBuilder
    private var sheetContent: some View {
        switch ScreenState(load: model.loadState, hasContent: model.transaction(withID: transactionID) != nil) {
        case .content:
            TransactionDetailView(
                model: model,
                transactionID: transactionID,
                dependencies: dependencies,
                onDeleted: { dismiss() }
            )
        case .loading:
            LoadingStateView()
        case .failed(let errorMessage):
            ErrorStateView(message: errorMessage) {
                Task { await model.load(transactionID: transactionID) }
            }
        case .empty:
            EmptyStateView(
                title: model.wasDeleted(transactionID)
                    ? String(localized: "Transaktion wurde gelöscht")
                    : String(localized: "Transaktion nicht gefunden"),
                message: String(localized: "Diese Transaktion gibt es nicht mehr."),
                systemImage: "trash"
            ) {
                Button("Fertig") { dismiss() }
                    .secondaryActionStyle()
            }
        }
    }
}
