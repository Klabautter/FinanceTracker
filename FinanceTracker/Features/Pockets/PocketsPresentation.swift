import Foundation

enum PocketStatus: String, CaseIterable, Identifiable, Sendable {
    case active
    case upcoming
    case completed

    var id: Self { self }

    var title: String {
        switch self {
        case .active: String(localized: "Aktiv")
        case .upcoming: String(localized: "Zukünftig")
        case .completed: String(localized: "Abgeschlossen")
        }
    }

    var systemImage: String {
        switch self {
        case .active: "play.circle.fill"
        case .upcoming: "clock"
        case .completed: "checkmark.circle"
        }
    }

    static func status(
        startDate: Date,
        endDateExclusive: Date,
        now: Date
    ) -> PocketStatus {
        if now < startDate { return .upcoming }
        if now >= endDateExclusive { return .completed }
        return .active
    }
}

enum PocketEditorValidationError: Error, Equatable, Sendable {
    case emptyName
    case noAccount
    case invalidDateRange
    case dateConversionFailed

    var message: String {
        switch self {
        case .emptyName: String(localized: "Bitte einen Namen eingeben.")
        case .noAccount: String(localized: "Bitte mindestens ein Konto oder eine Karte auswählen.")
        case .invalidDateRange: String(localized: "Das Bis-Datum darf nicht vor dem Von-Datum liegen.")
        case .dateConversionFailed: String(localized: "Der gewählte Zeitraum konnte nicht verarbeitet werden.")
        }
    }
}

struct PocketEditorInput: Equatable, Sendable {
    /// Steht ab dem Öffnen des Editors fest: Mehrfaches Speichern trifft
    /// immer dieselbe Sammlung.
    let id: UUID
    var name: String
    var systemIconName: String
    var startDateInclusive: Date
    var endDateInclusive: Date
    /// Alle Konten der Sammlung, auch getrennte.
    var selectedAccountIDs: Set<UUID>

    init(
        name: String = "",
        systemIconName: String = "airplane",
        startDateInclusive: Date = Date(),
        endDateInclusive: Date? = nil,
        selectedAccountIDs: Set<UUID> = [],
        calendar: Calendar = .current
    ) {
        id = UUID()
        self.name = name
        self.systemIconName = systemIconName
        self.startDateInclusive = calendar.startOfDay(for: startDateInclusive)
        self.endDateInclusive = calendar.startOfDay(
            for: endDateInclusive
                ?? calendar.date(byAdding: .day, value: 7, to: startDateInclusive)
                ?? startDateInclusive
        )
        self.selectedAccountIDs = selectedAccountIDs
    }

    init(collection: TransactionCollection, calendar: Calendar = .current) {
        id = collection.id
        name = collection.name
        systemIconName = collection.systemIconName
        startDateInclusive = calendar.startOfDay(for: collection.startDate)
        endDateInclusive = calendar.startOfDay(
            for: calendar.date(byAdding: .day, value: -1, to: collection.endDateExclusive)
                ?? collection.startDate
        )
        selectedAccountIDs = collection.accountIDs
    }

    func validationError(calendar: Calendar = .current) -> PocketEditorValidationError? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .emptyName
        }
        if selectedAccountIDs.isEmpty {
            return .noAccount
        }
        if calendar.startOfDay(for: endDateInclusive) < calendar.startOfDay(for: startDateInclusive) {
            return .invalidDateRange
        }
        return nil
    }

    func collection(
        replacing existing: TransactionCollection?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> TransactionCollection {
        if let error = validationError(calendar: calendar) {
            throw error
        }

        let start = calendar.startOfDay(for: startDateInclusive)
        let inclusiveEnd = calendar.startOfDay(for: endDateInclusive)
        guard let exclusiveEnd = calendar.date(byAdding: .day, value: 1, to: inclusiveEnd) else {
            throw PocketEditorValidationError.dateConversionFailed
        }

        return try TransactionCollection(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            systemIconName: systemIconName.isEmpty ? "tag" : systemIconName,
            startDate: start,
            endDateExclusive: exclusiveEnd,
            accountIDs: selectedAccountIDs,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
    }
}

struct PocketListItem: Identifiable, Hashable, Sendable {
    let snapshot: TransactionCollectionSnapshot
    let status: PocketStatus

    var id: UUID { snapshot.collection.id }
    var collection: TransactionCollection { snapshot.collection }
}

struct PocketTransactionRow: Identifiable, Hashable, Sendable {
    let transaction: Transaction
    let account: String
    let category: String
    var accountColor: CategoryColorToken = .gray
    var assignedCategory: Category?
    let overrideDecision: TransactionCollectionOverrideDecision?

    var id: UUID { transaction.id }
    var date: Date { transaction.displayDate }
    var merchant: String { transaction.effectiveMerchantName }
    var amount: Decimal { transaction.amount.amount }
    var isManuallyAdded: Bool { overrideDecision == .include }
    var isExcluded: Bool { overrideDecision == .exclude }
}
