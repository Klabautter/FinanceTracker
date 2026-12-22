import SwiftUI

/// Symbol einer Transaktion oder eines Zahlungsplans am Mac: das Symbol der
/// Kategorie in ihrer Farbe; ohne Kategorie ein gestrichelter Ring mit
/// Etikett: „noch einordnen“.
struct CategoryAvatar: View {
    let category: Category?
    /// Einnahme eines Zahlungsplans: ohne Kategorie grün statt Ring.
    var isPlannedIncome = false
    var size: CGFloat = 34

    var body: some View {
        Group {
            if let category {
                IconTile(systemName: category.systemIconName, color: category.colorToken.color, size: size)
            } else if isPlannedIncome {
                IconTile(systemName: "arrow.down.left", color: CategoryColorToken.green.color, size: size)
            } else {
                Image(systemName: "tag")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .overlay(
                        Circle().strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5]))
                    )
            }
        }
        .accessibilityHidden(true)
    }
}
