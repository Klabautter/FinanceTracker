import Foundation

struct TransactionSnapshot: Codable, Sendable, Hashable {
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
    var createdAt: Date
    var updatedAt: Date

    init(transaction: Transaction) {
        self.accountID = transaction.accountID
        self.sourceRaw = transaction.source.rawValue
        self.externalID = transaction.externalID
        self.sourceFingerprint = transaction.sourceFingerprint
        self.statusRaw = transaction.status.rawValue
        self.kindRaw = transaction.kind.rawValue
        self.amountValue = transaction.amount.amount.description
        self.amountCurrencyRaw = transaction.amount.currency.rawValue
        self.bookedAt = transaction.bookedAt
        self.authorizedAt = transaction.authorizedAt
        self.valueDate = transaction.valueDate
        self.rawDescription = transaction.rawDescription
        self.rawMerchantName = transaction.rawMerchantName
        self.merchantID = transaction.merchantID
        self.merchantDisplayName = transaction.merchantDisplayName
        self.categoryID = transaction.categoryID
        self.paymentMethodRaw = transaction.paymentMethod?.rawValue
        self.originalCurrencyRaw = transaction.originalCurrency?.rawValue
        self.originalAmountValue = transaction.originalAmount.map(\.description)
        self.cryptoAsset = transaction.cryptoAsset
        self.cryptoAmountValue = transaction.cryptoAmount.map(\.description)
        self.cashbackAmountValue = transaction.cashbackAmount.map(\.description)
        self.cashbackCurrencyRaw = transaction.cashbackCurrency?.rawValue
        self.importBatchID = transaction.importBatchID
        self.createdAt = transaction.createdAt
        self.updatedAt = transaction.updatedAt
    }

    /// Stellt die Buchung vor dem Import wieder her. Ein unlesbarer Wert
    /// wirft, statt als „manuell", „gebucht" oder 0 zurückzukehren (§23).
    func restoring(id: UUID) throws -> Transaction {
        guard let source = TransactionSource(rawValue: sourceRaw) else {
            throw ImportMutationError.corruptSnapshot(field: "source", raw: sourceRaw)
        }
        guard let status = TransactionStatus(rawValue: statusRaw) else {
            throw ImportMutationError.corruptSnapshot(field: "status", raw: statusRaw)
        }
        // Leer ist eine Buchung ohne Art; ein unbekannter Wert ist unlesbar.
        let kind: TransactionKind
        if let kindRaw, !kindRaw.isEmpty {
            guard let known = TransactionKind(rawValue: kindRaw) else {
                throw ImportMutationError.corruptSnapshot(field: "kind", raw: kindRaw)
            }
            kind = known
        } else {
            kind = .unknown
        }
        guard let amount = Decimal.strictPersistence(amountValue) else {
            throw ImportMutationError.corruptSnapshot(field: "amount", raw: amountValue)
        }
        // Vorhandene, aber unlesbare Nebenbeträge werfen wie der Hauptbetrag.
        func optionalAmount(_ raw: String?, _ field: String) throws -> Decimal? {
            guard let raw else { return nil }
            guard let value = Decimal.strictPersistence(raw) else {
                throw ImportMutationError.corruptSnapshot(field: field, raw: raw)
            }
            return value
        }
        let originalAmount = try optionalAmount(originalAmountValue, "originalAmount")
        let cryptoAmount = try optionalAmount(cryptoAmountValue, "cryptoAmount")
        let cashbackAmount = try optionalAmount(cashbackAmountValue, "cashbackAmount")
        return Transaction(
            id: id,
            accountID: accountID,
            source: source,
            externalID: externalID,
            sourceFingerprint: sourceFingerprint,
            status: status,
            kind: kind,
            amount: Money(
                amount: amount,
                currency: CurrencyCode(amountCurrencyRaw)
            ),
            bookedAt: bookedAt,
            authorizedAt: authorizedAt,
            valueDate: valueDate,
            rawDescription: rawDescription,
            rawMerchantName: rawMerchantName,
            merchantID: merchantID,
            merchantDisplayName: merchantDisplayName,
            categoryID: categoryID,
            paymentMethod: paymentMethodRaw.flatMap(PaymentMethod.init(rawValue:)),
            originalCurrency: originalCurrencyRaw.map(CurrencyCode.init),
            originalAmount: originalAmount,
            cryptoAsset: cryptoAsset,
            cryptoAmount: cryptoAmount,
            cashbackAmount: cashbackAmount,
            cashbackCurrency: cashbackCurrencyRaw.map(CurrencyCode.init),
            importBatchID: importBatchID,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

struct ImportMutation: Codable, Sendable, Hashable {
    enum Kind: String, Codable, Sendable {
        case inserted
        case updated
    }

    let transactionID: UUID
    let kind: Kind
    let previousSnapshot: TransactionSnapshot?

    /// Merkt den Stand der Buchung vor ihrer Änderung.
    static func update(of transaction: Transaction) -> ImportMutation {
        ImportMutation(
            transactionID: transaction.id,
            kind: .updated,
            previousSnapshot: TransactionSnapshot(transaction: transaction)
        )
    }
}

/// Ein gespeicherter Vorher-Stand eines Imports ist nicht mehr lesbar.
enum ImportMutationError: Error, Equatable, Sendable {
    case corruptSnapshot(field: String, raw: String)
}
