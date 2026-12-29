import Foundation
import SwiftData

extension DemoDataFactory {
    /// Schreibt die erfundenen Daten in eine Datenbank: Demo-Modus, Vorschauen
    /// und der Screenshot-Modus (`-screenshot-demo`), immer in einem eigenen Store.
    static func insert(into container: ModelContainer) throws {
        let context = ModelContext(container)
        let data = make()
        for account in data.accounts {
            context.insert(SDAccountEntity(from: account))
            // V13-Sidecar: Anfangsbestand (z. B. Geldbeutel) mit einfügen.
            if let opening = account.openingBalance {
                context.insert(SDAccountOpeningBalanceEntity(accountID: account.id, amount: opening, date: account.openingBalanceDate))
            }
            if let reported = account.reportedBalance {
                context.insert(SDAccountReportedBalanceEntity(accountID: account.id, balance: reported))
            }
        }
        for category in data.categories {
            context.insert(SDCategoryEntity(from: category))
        }
        for merchant in data.merchants {
            context.insert(SDMerchantEntity(from: merchant))
        }
        for transaction in data.transactions {
            context.insert(SDTransactionEntity(from: transaction))
        }
        for collection in data.transactionCollections {
            context.insert(try SDTransactionCollectionEntity(from: collection))
        }
        for budget in data.budgets {
            context.insert(SDBudget2Entity(from: budget))
        }
        for commitment in data.commitments {
            context.insert(SDRecurringCommitmentEntity(from: commitment))
        }
        // Import-Verlauf mit fehlgeschlagenen Zeilen (validiert wie jeder
        // Schreibpfad, damit Rückgängig-Daten nie still verloren gehen).
        for batch in data.importBatches {
            context.insert(try SDImportBatchEntity(from: batch))
        }
        try context.save()
    }
}
