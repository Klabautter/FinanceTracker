import Foundation

extension DateInterval {
    /// Prüft ein fachliches Zeitfenster nach der einheitlichen Semantik
    /// `[start, end)`: Start inklusive, Ende exklusiv.
    func containsHalfOpen(_ date: Date) -> Bool {
        start <= date && date < end
    }
}

enum TransactionSortOrder: String, Codable, Sendable, Hashable, CaseIterable {
    case dateDescending
    case dateAscending
    case amountDescending
    case amountAscending
    case merchantAscending
    case merchantDescending

    var displayName: String {
        switch self {
        case .dateDescending: String(localized: "Neueste zuerst")
        case .dateAscending: String(localized: "Älteste zuerst")
        case .amountDescending: String(localized: "Höchster Betrag")
        case .amountAscending: String(localized: "Niedrigster Betrag")
        case .merchantAscending: String(localized: "Händler A–Z")
        case .merchantDescending: String(localized: "Händler Z–A")
        }
    }
}

/// WP9 (§71): Tag-Match-Semantik der Query, ANY (eines der Tags) oder
/// ALL (alle Tags, global korrekt via ID-Intersect-Pushdown).
enum TagMatchMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case any
    case all

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .any: String(localized: "Eines der Tags")
        case .all: String(localized: "Alle Tags")
        }
    }
}

struct TransactionQuery: Sendable, Hashable {
    var searchText: String = ""
    var dateInterval: DateInterval?
    var accountIDs: Set<UUID> = []
    var categoryIDs: Set<UUID> = []
    var statuses: Set<TransactionStatus> = []
    var tagIDs: Set<UUID> = []
    var tagMatchMode: TagMatchMode = .any
    var sources: Set<TransactionSource> = []

    func matches(_ transaction: Transaction) -> Bool {
        if let interval = dateInterval {
            guard interval.containsHalfOpen(transaction.displayDate) else { return false }
        }

        if !accountIDs.isEmpty, !accountIDs.contains(transaction.accountID) {
            return false
        }

        if !categoryIDs.isEmpty {
            guard let categoryID = transaction.categoryID, categoryIDs.contains(categoryID) else {
                return false
            }
        }

        if !statuses.isEmpty, !statuses.contains(transaction.status) {
            return false
        }

        if !sources.isEmpty, !sources.contains(transaction.source) {
            return false
        }

        if !tagIDs.isEmpty {
            let txnTags = Set(transaction.tagIDs ?? [])
            switch tagMatchMode {
            case .any:
                if txnTags.isDisjoint(with: tagIDs) { return false }
            case .all:
                if !tagIDs.isSubset(of: txnTags) { return false }
            }
        }

        if !searchText.isEmpty {
            let needle = searchText.lowercased()
            let haystacks = [
                transaction.effectiveMerchantName,
                transaction.rawMerchantName ?? "",
                transaction.rawDescription ?? ""
            ]
            if !haystacks.contains(where: { $0.lowercased().contains(needle) }) {
                return false
            }
        }

        return true
    }
}
