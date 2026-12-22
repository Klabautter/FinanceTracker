import SwiftUI

/// Kategorie in einer Tabellenspalte: am Mac Symbol in Kategoriefarbe, am
/// iPhone Farbpunkt, daneben der Name.
struct CategoryCell: View {
    let category: Category?

    var body: some View {
        HStack(spacing: 6) {
            if let category {
                #if os(macOS)
                IconTile(systemName: category.systemIconName, color: category.colorToken.color, size: 20)
                #else
                CategoryDot(category: category)
                #endif
                Text(category.name)
            } else {
                Text(Category.uncategorizedDisplayName)
                    .foregroundStyle(.secondary)
            }
        }
        // Gleiche Zeilenhöhe mit und ohne Symbol.
        .frame(minHeight: 20)
        .font(.callout)
        .lineLimit(1)
        .help(category?.name ?? Category.uncategorizedDisplayName)
    }
}

extension Category {
    static var uncategorizedDisplayName: String { String(localized: "Ohne Kategorie") }
}
