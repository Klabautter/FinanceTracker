import SwiftUI

extension TagColorToken {
    /// Derselbe Farbsatz wie für Kategorien; beide führen dieselben Namen.
    var categoryToken: CategoryColorToken { CategoryColorToken(rawValue: rawValue) ?? .gray }
    var color: Color { categoryToken.color }
    var localizedName: String { categoryToken.localizedName }
}
