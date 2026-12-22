import Foundation

/// Farbname einer Kategorie. Gehört zur App und zur Widget-Erweiterung.
enum CategoryColorToken: String, Codable, Sendable, CaseIterable {
    case blue
    case green
    case orange
    case purple
    case red
    case teal
    case yellow
    case indigo
    case gray
}
