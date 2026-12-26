import Foundation
@preconcurrency import SwiftData

/// V13: Anfangsbestand pro Konto, neue 1:1-Sidecar-Tabelle
/// `SDAccountOpeningBalanceEntity` (accountID → Betrag/Stichtag), damit
/// Bargeld und Konten ohne Anbindung einen echten Kontostand bekommen.
/// Ältestes veröffentlichtes Schema. `SDBudgetEntity` ist die frühere,
/// ungenutzte Budget-Tabelle und bleibt nur für die Form erhalten.
enum FinanceTrackerSchemaV13: VersionedSchema {
    static let versionIdentifier = Schema.Version(13, 0, 0)

    static var models: [any PersistentModel.Type] {
        [
            SDAccountEntity.self,
            SDCategoryEntity.self,
            SDMerchantEntity.self,
            FinanceTrackerSchemaV16.SDTransactionEntity.self,
            SDRuleEntity.self,
            SDImportBatchEntity.self,
            SDConnectionEntity.self,
            SDTransactionAnnotationEntity.self,
            SDTagEntity.self,
            SDBudgetEntity.self,
            SDBudget2Entity.self,
            SDTransactionSplitLineEntity.self,
            SDRecurringCommitmentEntity.self,
            SDRecurringOccurrenceEntity.self,
            SDBudgetAmountHistoryEntity.self,
            SDTransactionAttachmentEntity.self,
            SDTransactionTagEntity.self,
            SDTransactionSearchEntity.self,
            SDTransactionCollectionEntity.self,
            SDTransactionCollectionOverrideEntity.self,
            SDBudgetGoalEntity.self,
            SDSharedExpenseShareEntity.self,
            SDAccountOpeningBalanceEntity.self
        ]
    }
}

/// V14: zuletzt gemeldeter Kontostand (Bank oder Datei) pro Konto, neue
/// 1:1-Sidecar-Tabelle `SDAccountReportedBalanceEntity`. Rein additiv →
/// lightweight.
enum FinanceTrackerSchemaV14: VersionedSchema {
    static let versionIdentifier = Schema.Version(14, 0, 0)

    static var models: [any PersistentModel.Type] {
        FinanceTrackerSchemaV13.models + [SDAccountReportedBalanceEntity.self]
    }
}

/// V15: Nutzer-Einstellungen je Konto („Nicht zum Gesamtstand zählen"),
/// neue 1:1-Sidecar-Tabelle `SDAccountSettingsEntity`. Rein additiv →
/// lightweight.
enum FinanceTrackerSchemaV15: VersionedSchema {
    static let versionIdentifier = Schema.Version(15, 0, 0)

    static var models: [any PersistentModel.Type] {
        FinanceTrackerSchemaV14.models + [SDAccountSettingsEntity.self]
    }
}

/// V16: Anzeige-Einstellung je Konto („In der Kontenliste ausblenden"),
/// neue 1:1-Sidecar-Tabelle `SDAccountVisibilityEntity`. Rein additiv →
/// lightweight.
enum FinanceTrackerSchemaV16: VersionedSchema {
    static let versionIdentifier = Schema.Version(16, 0, 0)

    static var models: [any PersistentModel.Type] {
        FinanceTrackerSchemaV15.models + [SDAccountVisibilityEntity.self]
    }
}

/// V17: Indizes auf der Buchungstabelle (Datum, Konto + Datum, Import,
/// Bank-ID). Ein Index allein ändert die Prüfsumme nicht; der Hash-Modifier
/// an `effectiveDateValue` löst eine Leichtgewicht-Migration aus, bei der
/// bestehende Datenbanken die Indizes bekommen. Spalten bleiben gleich.
enum FinanceTrackerSchemaV17: VersionedSchema {
    static let versionIdentifier = Schema.Version(17, 0, 0)

    static var models: [any PersistentModel.Type] {
        FinanceTrackerSchemaV16.models.map { model in
            model == FinanceTrackerSchemaV16.SDTransactionEntity.self ? SDTransactionEntity.self : model
        }
    }
}

/// Migrationskette ab V13: ausschließlich Lightweight-Stages.
///
/// Bewusst KEINE Custom-Stages: Der SwiftData-Staged-Migration-Manager
/// bricht die Kette, wenn auf eine Custom-Stage weitere Versionen folgen
/// („loadIssueModelContainer“). Datenübernahmen laufen stattdessen
/// idempotent beim Laden im `PersistenceModelActor`.
enum FinanceTrackerMigrationPlan: SchemaMigrationPlan {
    /// Tabellen der aktuellen Version (offener Store, Wiederherstellung).
    static var currentModels: [any PersistentModel.Type] { FinanceTrackerSchemaV17.models }

    static var schemas: [any VersionedSchema.Type] {
        [
            FinanceTrackerSchemaV13.self,
            FinanceTrackerSchemaV14.self,
            FinanceTrackerSchemaV15.self,
            FinanceTrackerSchemaV16.self,
            FinanceTrackerSchemaV17.self
        ]
    }

    static var stages: [MigrationStage] {
        [
            .lightweight(
                fromVersion: FinanceTrackerSchemaV13.self,
                toVersion: FinanceTrackerSchemaV14.self
            ),
            .lightweight(
                fromVersion: FinanceTrackerSchemaV14.self,
                toVersion: FinanceTrackerSchemaV15.self
            ),
            .lightweight(
                fromVersion: FinanceTrackerSchemaV15.self,
                toVersion: FinanceTrackerSchemaV16.self
            ),
            .lightweight(
                fromVersion: FinanceTrackerSchemaV16.self,
                toVersion: FinanceTrackerSchemaV17.self
            )
        ]
    }
}
