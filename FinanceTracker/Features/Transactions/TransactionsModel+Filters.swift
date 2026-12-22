import Foundation

/// Ein gesetzter Listenfilter. Jeder lässt sich einzeln entfernen; die
/// Liste aller gesetzten Filter ist zugleich die Quelle für deren Anzahl,
/// damit kein Filter wirkt, ohne sichtbar zu sein.
enum TransactionActiveFilter: Hashable, Sendable {
    case category(UUID)
    case tag(UUID)
    case account(UUID)
    case status(TransactionStatus)
    case period(TransactionPeriodFilter)
}

extension TransactionsModel {
    var activeFilters: [TransactionActiveFilter] {
        var filters: [TransactionActiveFilter] = []
        if let filterCategoryID { filters.append(.category(filterCategoryID)) }
        if let filterStatus { filters.append(.status(filterStatus)) }
        if filterPeriod != .all { filters.append(.period(filterPeriod)) }
        if let filterAccountID { filters.append(.account(filterAccountID)) }
        // Feste Reihenfolge, auch für Tags, die es nicht mehr gibt.
        filters += filterTagIDs
            .sorted { (tagName($0), $0.uuidString) < (tagName($1), $1.uuidString) }
            .map(TransactionActiveFilter.tag)
        return filters
    }

    /// Anzahl aktiver Listenfilter (ohne Suche und Sortierung).
    var activeFilterCount: Int { activeFilters.count }

    func clearFilter(_ filter: TransactionActiveFilter) {
        switch filter {
        case .category: filterCategoryID = nil
        case .tag(let id): filterTagIDs.remove(id)
        case .account: filterAccountID = nil
        case .status: filterStatus = nil
        case .period: filterPeriod = .all
        }
    }

    func title(for filter: TransactionActiveFilter) -> String {
        switch filter {
        case .category(let id):
            return categoriesByID[id]?.name ?? String(localized: "Kategorie")
        case .tag(let id):
            return tagName(id)
        case .account(let id):
            return accountLabelsByID[id] ?? String(localized: "Konto")
        case .status(let status):
            return status.displayName
        case .period(.custom):
            return "\(AppDateFormatter.day(filterCustomStart)) – \(AppDateFormatter.day(filterCustomEnd))"
        case .period(let period):
            return period.displayName
        }
    }

    /// Farbe des gefilterten Dings; `nil`, wenn es keine hat (Zeitraum, Status).
    func colorToken(for filter: TransactionActiveFilter) -> CategoryColorToken? {
        switch filter {
        case .category(let id): categoriesByID[id]?.colorToken
        case .tag(let id): allTags.first { $0.id == id }?.colorToken.categoryToken
        case .account(let id): accountColors[id]
        case .status, .period: nil
        }
    }

    /// Kategorien für den Filter: die Hauptkategorien und, falls gerade eine
    /// Unterkategorie gefiltert ist (Schnellfilter der Suche), auch diese.
    /// Sonst zeigte die Auswahl nichts an.
    var filterableCategories: [Category] {
        guard let id = filterCategoryID, let selected = categoriesByID[id], selected.parentID != nil else {
            return parentCategories
        }
        return parentCategories + [selected]
    }

    private func tagName(_ id: UUID) -> String {
        allTags.first { $0.id == id }?.name ?? String(localized: "Tag")
    }
}
