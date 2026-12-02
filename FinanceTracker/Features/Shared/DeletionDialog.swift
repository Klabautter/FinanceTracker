import SwiftUI

extension View {
    /// Rückfrage vor dem Löschen. iOS zeigt sie nur über der sichtbaren
    /// Seite: Eine Liste, deren Detailseite ebenfalls löschen kann, hängt sie
    /// deshalb an beide und schaltet mit `isActive` die verdeckte ab. Sonst
    /// erschiene sie erst nach dem Zurückgehen.
    func deletionDialog<Item>(
        _ title: LocalizedStringKey,
        message: LocalizedStringKey,
        pending: Binding<Item?>,
        isActive: Bool = true,
        onDelete: @escaping (Item) -> Void
    ) -> some View {
        confirmationDialog(
            title,
            isPresented: Binding(
                get: { isActive && pending.wrappedValue != nil },
                set: { if !$0, isActive { pending.wrappedValue = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Löschen", role: .destructive) {
                guard let item = pending.wrappedValue else { return }
                pending.wrappedValue = nil
                onDelete(item)
            }
            Button("Abbrechen", role: .cancel) { pending.wrappedValue = nil }
        } message: {
            Text(message)
        }
    }
}
