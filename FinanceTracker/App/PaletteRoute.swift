import Foundation

enum PaletteRoute: Equatable {
    case section(AppSection)
    case reviewQueue
    case settings
    case transaction(UUID)
    case account(UUID)
    case category(UUID)
    case tag(UUID)
    case transactionsScope(AnalyticsScope)
}
