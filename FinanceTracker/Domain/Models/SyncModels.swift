import Foundation

/// Alle synchronisierbaren Domänen-Entitäten (vollständiger Backup-Umfang
/// plus der Planbetrag aus den Einstellungen). Die Reihenfolge definiert gleichzeitig die Abhängigkeits-
/// reihenfolge beim Einspielen (Eltern vor Kindern).
enum SyncEntityKind: String, CaseIterable, Codable, Hashable, Sendable {
    case account
    case category
    case merchant
    case tag
    case connection
    case importBatch
    case transaction
    case annotation
    case transactionCollection
    case transactionCollectionOverride
    case rule
    case budget
    case budgetAmountHistory
    case recurringCommitment
    case recurringOccurrence
    case splitLine
    case sharedExpenseShare
    case attachment
    case plannedSpending

    /// Einfüge-Priorität beim Anwenden empfangener Datensätze (kleiner = zuerst).
    var applyOrder: Int {
        switch self {
        case .account: 0
        case .category: 1
        case .merchant: 2
        case .tag: 3
        case .connection: 4
        case .importBatch: 5
        case .transaction: 6
        case .annotation: 7
        case .transactionCollection: 8
        case .transactionCollectionOverride: 9
        case .rule: 10
        case .budget: 11
        case .budgetAmountHistory: 12
        case .recurringCommitment: 13
        case .recurringOccurrence: 14
        case .splitLine: 15
        case .sharedExpenseShare: 16
        case .attachment: 17
        case .plannedSpending: 18
        }
    }
}

/// Stabile, geräteübergreifende Kennung eines Sync-Datensatzes.
/// Format in CloudKit: `<entityKind>:<entityKey>` (z. B. `transaction:<UUID>`).
struct SyncRecordID: Hashable, Codable, Sendable, Comparable {
    let entityKind: SyncEntityKind
    let entityKey: String

    /// Der Planbetrag existiert genau einmal, deshalb ein fester Schlüssel.
    static let plannedSpending = SyncRecordID(entityKind: .plannedSpending, entityKey: "default")

    var recordName: String {
        "\(entityKind.rawValue):\(entityKey)"
    }

    init(entityKind: SyncEntityKind, entityKey: String) {
        self.entityKind = entityKind
        self.entityKey = entityKey
    }

    init?(recordName: String) {
        let parts = recordName.split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              let kind = SyncEntityKind(rawValue: String(parts[0])),
              !parts[1].isEmpty else {
            return nil
        }
        self.entityKind = kind
        self.entityKey = String(parts[1])
    }

    static func < (lhs: SyncRecordID, rhs: SyncRecordID) -> Bool {
        if lhs.entityKind.applyOrder != rhs.entityKind.applyOrder {
            return lhs.entityKind.applyOrder < rhs.entityKind.applyOrder
        }
        return lhs.entityKey < rhs.entityKey
    }
}

/// Versionierter Klartext-Umschlag vor der Client-Side-Verschlüsselung (Rule 34).
struct SyncRecordEnvelope: Equatable, Codable, Sendable {
    static let currentFormatVersion = 1

    let formatVersion: Int
    let entityKind: SyncEntityKind
    let entityKey: String
    let modifiedAt: Date
    let payload: Data
    /// Relativer Pfad einer Belegdatei (nur bei `entityKind == .attachment`).
    let attachmentRelativePath: String?

    init(
        formatVersion: Int = Self.currentFormatVersion,
        entityKind: SyncEntityKind,
        entityKey: String,
        modifiedAt: Date,
        payload: Data,
        attachmentRelativePath: String? = nil
    ) {
        self.formatVersion = formatVersion
        self.entityKind = entityKind
        self.entityKey = entityKey
        self.modifiedAt = modifiedAt
        self.payload = payload
        self.attachmentRelativePath = attachmentRelativePath
    }
}

/// Verschlüsselter Datensatz für den Transport (CloudKit oder Test-Relay).
/// Enthält keinerlei Finanz-Klartext: nur Record-ID, Änderungszeitpunkt und
/// AES-256-GCM-Ciphertext.
struct EncryptedSyncRecord: Equatable, Sendable {
    let recordID: SyncRecordID
    let formatVersion: Int
    let modifiedAt: Date
    let encryptedPayload: Data
    /// AES-256-GCM-verschlüsselter Inhalt einer Belegdatei (optional).
    let encryptedAttachmentData: Data?
}

/// Ergebnis eines Sync-Durchlaufs (für Statusanzeige und Tests).
struct SyncSummary: Equatable, Sendable {
    var uploaded: Int = 0
    var downloaded: Int = 0
    var deletedLocally: Int = 0
    var deletedRemotely: Int = 0
    /// Entfernte Datensätze, die in diesem Lauf nicht lesbar waren und
    /// deshalb nicht übernommen wurden (werden beim nächsten Lauf erneut geladen).
    var unreadableRemoteRecords: Int = 0

    var hasChanges: Bool {
        uploaded > 0 || downloaded > 0 || deletedLocally > 0 || deletedRemotely > 0
    }
}

/// Expliziter Sync-Zustand für die Oberfläche (AGENTS #37).
enum CloudSyncStatus: Equatable, Sendable {
    case disabled
    case unavailable(String)
    case idle(lastSyncedAt: Date?)
    case syncing
    case failed(String)
}
