import Foundation

/// Buchungen mit allem, was in der Datenbank nur zusammen mit ihnen besteht.
/// Damit holt „Rückgängig" gelöschte Buchungen vollständig zurück. Belege
/// gehören nicht dazu: Ihre Dateien sind nach dem Löschen weg.
struct TransactionBundle: Sendable {
    var transactions: [Transaction]
    var annotations: [TransactionAnnotation]
    var splitLines: [TransactionSplitLine]
    var shares: [SharedExpenseShare]
    var collectionOverrides: [TransactionCollectionOverride]
    var occurrences: [RecurringOccurrence]
}
