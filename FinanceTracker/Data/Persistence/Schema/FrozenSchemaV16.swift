import Foundation
import SwiftData

/// Eingefrorene Form von `SDTransactionEntity`, wie sie bis Schema V16
/// ausgeliefert wurde. V13–V16 verweisen auf diese Kopie, damit bestehende
/// Datenbanken weiter erkannt werden, wenn die lebende Entity sich ändert
/// (siehe `FrozenSchemaTests`). Nie verändern.
extension FinanceTrackerSchemaV16 {
    @Model
    final class SDTransactionEntity {
        @Attribute(.unique) var id: UUID

        var accountID: UUID

        var sourceRaw: String
        var externalID: String?
        var sourceFingerprint: String?

        var statusRaw: String
        var kindRaw: String?

        var amountValue: String
        var amountCurrencyRaw: String

        var bookedAt: Date?
        var authorizedAt: Date?
        var valueDate: Date?
        var effectiveDateValue: Date?

        var rawDescription: String?
        var rawMerchantName: String?

        var merchantID: UUID?
        var merchantDisplayName: String?

        var categoryID: UUID?

        var paymentMethodRaw: String?

        var originalCurrencyRaw: String?
        var originalAmountValue: String?

        var cryptoAsset: String?
        var cryptoAmountValue: String?

        var cashbackAmountValue: String?
        var cashbackCurrencyRaw: String?
        var importBatchID: UUID?
        var searchableText: String?
        var note: String?

        var reviewed: Bool?
        var excludedFromAnalytics: Bool?
        var tagIDsJSON: Data?

        var createdAt: Date
        var updatedAt: Date

        init(
            id: UUID,
            accountID: UUID,
            sourceRaw: String,
            statusRaw: String,
            amountValue: String,
            amountCurrencyRaw: String,
            createdAt: Date,
            updatedAt: Date
        ) {
            self.id = id
            self.accountID = accountID
            self.sourceRaw = sourceRaw
            self.statusRaw = statusRaw
            self.amountValue = amountValue
            self.amountCurrencyRaw = amountCurrencyRaw
            self.createdAt = createdAt
            self.updatedAt = updatedAt
        }
    }
}
