import Foundation

/// Die Hauptaktion bestimmt den einzigen Platz einer Buchung in der Liste.
/// Weitere Gründe bleiben in derselben Zeile sichtbar.
struct ReviewQueueLayout {
    enum Section: CaseIterable, Identifiable {
        case suggestions, categorize, transfers, foreignCurrency, merchant, unconfirmed
        var id: Self { self }

        func title(count: Int) -> String {
            switch self {
            case .suggestions: count == 1 ? String(localized: "Vorschlag") : String(localized: "Vorschläge")
            case .categorize: String(localized: "Kategorie wählen")
            case .transfers: String(localized: "Umbuchungen prüfen")
            case .foreignCurrency: String(localized: "Fremdwährung")
            case .merchant: String(localized: "Händler unbekannt")
            case .unconfirmed: String(localized: "Nicht bestätigt")
            }
        }
    }

    struct Row: Identifiable {
        let entry: ReviewQueueEntry
        let suggestion: Category?
        let section: Section
        let reason: ReviewItem.Reason

        var id: UUID { entry.id }
        var otherReasons: [ReviewItem.Reason] { entry.reasons.filter { $0 != reason } }
        var merchant: String { entry.transaction.effectiveMerchantName }
        var date: Date { entry.transaction.displayDate }

        init(entry: ReviewQueueEntry, suggestion: Category?) {
            self.entry = entry
            self.suggestion = suggestion
            switch entry.primaryAction {
            case .categorize:
                section = suggestion == nil ? .categorize : .suggestions
                reason = .uncategorized
            case .confirmTransfer:
                section = .transfers
                reason = .possibleTransfer
            case .complete:
                if entry.reasons.contains(.unconfirmedPending) {
                    section = .unconfirmed
                    reason = .unconfirmedPending
                } else if entry.reasons.contains(.unknownMerchant) {
                    section = .merchant
                    reason = .unknownMerchant
                } else {
                    section = .foreignCurrency
                    reason = .foreignCurrency
                }
            }
        }
    }

    let sections: [Section: [Row]]
    let rows: [Row]
    let bulkCount: Int
    let hasOnlyHistorySuggestions: Bool

    @MainActor
    init(model: ReviewQueueModel) {
        let visible = model.entries.map { entry in
            Row(entry: entry, suggestion: entry.primaryAction == .categorize ? model.suggestionCategory(for: entry)?.0 : nil)
        }
        let groups = Dictionary(grouping: visible, by: \.section)
        sections = groups
        rows = Section.allCases.flatMap { groups[$0] ?? [] }
        bulkCount = model.bulkAcceptableEntries.count
        hasOnlyHistorySuggestions = bulkCount == groups[.suggestions]?.count
    }
}

extension ReviewItem.Reason {
    var reviewLabel: String {
        switch self {
        case .uncategorized: String(localized: "Ohne Kategorie")
        case .possibleTransfer: String(localized: "Mögliche Umbuchung")
        case .foreignCurrency: String(localized: "Fremdwährung")
        case .unknownMerchant: String(localized: "Händler unbekannt")
        case .unconfirmedPending: String(localized: "Nicht bestätigt")
        }
    }
}
