import SwiftUI

extension View {
    /// Rückfrage vor dem Löschen. iOS zeigt sie nur über der sichtbaren
    /// Seite: Eine Liste, deren Detailseite ebenfalls löschen kann, hängt sie
    /// deshalb an beide und schaltet mit `isActive` die verdeckte ab. Sonst
    /// erschiene sie erst nach dem Zurückgehen.
    ///
    /// Einheitlich für alle Rückfragen mit genau einer zerstörerischen
    /// Aktion (Löschen, Trennen, Entfernen) plus „Abbrechen“. Dialoge mit
    /// mehreren Wahlmöglichkeiten (z. B. „Verschieben“ oder „Löschen“) bauen
    /// weiter einen eigenen `confirmationDialog`.
    func deletionDialog<Item>(
        _ title: LocalizedStringKey,
        message: LocalizedStringKey,
        destructiveTitle: LocalizedStringKey = "Löschen",
        pending: Binding<Item?>,
        isActive: Bool = true,
        onDelete: @escaping (Item) -> Void
    ) -> some View {
        deletionDialog(
            title,
            pending: pending,
            isActive: isActive,
            destructiveTitle: { _ in destructiveTitle },
            message: { _ in Text(message) },
            onDelete: onDelete
        )
    }

    /// Variante, deren Nachricht und Aktionstitel vom vorgemerkten Eintrag
    /// abhängen (Name, Betrag).
    func deletionDialog<Item>(
        _ title: LocalizedStringKey,
        pending: Binding<Item?>,
        isActive: Bool = true,
        destructiveTitle: @escaping (Item) -> LocalizedStringKey = { _ in "Löschen" },
        message: @escaping (Item) -> Text,
        onDelete: @escaping (Item) -> Void
    ) -> some View {
        confirmationDialog(
            title,
            isPresented: Binding(
                get: { isActive && pending.wrappedValue != nil },
                set: { if !$0, isActive { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: pending.wrappedValue
        ) { item in
            Button(destructiveTitle(item), role: .destructive) {
                pending.wrappedValue = nil
                onDelete(item)
            }
            Button("Abbrechen", role: .cancel) { pending.wrappedValue = nil }
        } message: { item in
            message(item)
        }
    }

    /// Variante für Rückfragen ohne vorgemerkten Eintrag (ein Schalter).
    func deletionDialog(
        _ title: LocalizedStringKey,
        message: Text,
        destructiveTitle: LocalizedStringKey = "Löschen",
        isPresented: Binding<Bool>,
        onDelete: @escaping () -> Void
    ) -> some View {
        deletionDialog(
            title,
            pending: Binding<DeletionConfirmation?>(
                get: { isPresented.wrappedValue ? DeletionConfirmation() : nil },
                set: { isPresented.wrappedValue = $0 != nil }
            ),
            destructiveTitle: { _ in destructiveTitle },
            message: { _ in message },
            onDelete: { _ in onDelete() }
        )
    }
}

/// Platzhalter für Rückfragen, die an einem Schalter statt an einem
/// vorgemerkten Eintrag hängen.
private struct DeletionConfirmation {}
