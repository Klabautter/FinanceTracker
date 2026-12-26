import SwiftUI

/// Kategorieauswahl für Formulare, mit „Neue Kategorie …" am Ende: Überall,
/// wo man eine Kategorie zuordnet, lässt sich auch gleich eine anlegen. Die
/// neue Kategorie ist danach sofort ausgewählt.
struct CategorySelectionPicker: View {
    let title: String
    @Binding var selection: UUID?
    let categories: [Category]
    let dependencies: any HasCategoryRepository & HasChangeTracker
    /// Eintrag für „keine Kategorie".
    var noneTitle: String = Category.uncategorizedDisplayName

    @State private var createdCategories: [Category] = []
    @State private var showsEditor = false

    /// Platzhalter-Tag für „Neue Kategorie …": wird nie zur Auswahl.
    private static let createTag = UUID(uuidString: "00000000-0000-0000-0000-00000000C0DE")!

    private var options: [Category] {
        let known = Set(categories.map(\.id))
        return categories + createdCategories.filter { !known.contains($0.id) }
    }

    var body: some View {
        let available = options
        Picker(title, selection: Binding(
            get: { selection },
            set: { newValue in
                if newValue == Self.createTag {
                    showsEditor = true
                } else {
                    selection = newValue
                }
            }
        )) {
            Text(noneTitle).tag(UUID?.none)
            // Ein gespeicherter Wert kann vor seiner Auswahlliste eintreffen.
            // Auch bei einer inzwischen archivierten Kategorie bleibt er
            // erhalten, bis der Nutzer selbst eine andere Auswahl trifft.
            if let selection, !available.contains(where: { $0.id == selection }) {
                Text("Bisherige Kategorie behalten")
                    .tag(UUID?.some(selection))
                    .disabled(true)
            }
            ForEach(available) { category in
                CategoryMenuLabel(category: category).tag(UUID?.some(category.id))
            }
            Divider()
            Label("Neue Kategorie …", systemImage: "plus")
                .tag(UUID?.some(Self.createTag))
        }
        .sheet(isPresented: $showsEditor) {
            CategoryEditorSheet(
                dependencies: dependencies,
                editing: nil,
                onSaved: {},
                onCreated: { category in
                    createdCategories.append(category)
                    selection = category.id
                }
            )
        }
    }
}
