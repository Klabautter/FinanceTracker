import SwiftUI

extension CategoryColorToken {
    /// Eine Kategorie trägt überall ihre eigene Farbe, auch wenn zwei
    /// Kategorien dieselbe haben; „Ohne Kategorie“ und „Weitere“ sind grau.
    static func token(for category: Category?) -> CategoryColorToken {
        category?.colorToken ?? .gray
    }

    static func color(for category: Category?) -> Color {
        token(for: category).color
    }

    /// Budget: die Farbe seiner Kategorie, ohne Kategorie das Blau von
    /// „Ausgegeben“.
    static func budgetValues(category: Category?, isOverBudget: Bool = false) -> AppPaletteValues.Pair {
        isOverBudget ? AppPaletteValues.critical : category?.colorToken.values ?? AppPaletteValues.accent
    }

    static func budgetColor(category: Category?) -> Color {
        Color(budgetValues(category: category))
    }

    static func budgetBarColor(category: Category?, isOverBudget: Bool) -> Color {
        Color(budgetValues(category: category, isOverBudget: isOverBudget))
    }

    /// Zahlungsplan: die Farbe seiner Kategorie, eine Einnahme ohne
    /// Kategorie grün. Eine Ausgabe ohne Kategorie hat keine Farbe.
    static func planToken(category: Category?, direction: RecurringCommitment.Direction) -> CategoryColorToken? {
        category?.colorToken ?? (direction == .income ? .green : nil)
    }
}
