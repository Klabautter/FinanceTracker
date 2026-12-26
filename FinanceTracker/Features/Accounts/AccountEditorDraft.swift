import Foundation

/// Formularzustand für „Konto anlegen/bearbeiten": reine Logik ohne
/// SwiftUI, damit Validierung und Ergebnis testbar sind.
struct AccountEditorDraft: Identifiable, Equatable, Sendable {
    /// Steht ab dem Öffnen des Editors fest: Mehrfaches Speichern trifft
    /// immer dasselbe Konto.
    let id: UUID
    var name: String
    var type: AccountType
    var currency: CurrencyCode
    var hasOpeningBalance: Bool
    var openingBalance: Decimal?
    var openingBalanceDate: Date
    var excludedFromTotal: Bool
    var isHiddenInList: Bool
    let editing: Account?
    /// Die Währung bleibt fest, sobald Buchungen daran hängen (nie
    /// Währungen vermischen) oder die Bank sie vorgibt.
    let canChangeCurrency: Bool

    /// Neues Konto.
    init(baseCurrency: CurrencyCode, now: Date = Date()) {
        id = UUID()
        editing = nil
        canChangeCurrency = true
        name = ""
        type = .cash
        currency = baseCurrency
        hasOpeningBalance = false
        openingBalance = nil
        openingBalanceDate = now
        excludedFromTotal = false
        isHiddenInList = false
    }

    /// Vorhandenes Konto mit der geladenen Zahl seiner Buchungen.
    init(editing: Account, transactionCount: Int, now: Date = Date()) {
        id = editing.id
        self.editing = editing
        canChangeCurrency = transactionCount == 0 && editing.source != .openBanking
        name = editing.name
        type = editing.type
        currency = editing.currency
        hasOpeningBalance = editing.openingBalance != nil
        openingBalance = editing.openingBalance
        openingBalanceDate = editing.openingBalanceDate ?? now
        excludedFromTotal = editing.excludedFromTotal
        isHiddenInList = editing.isHiddenInList
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var validationMessage: String? {
        if trimmedName.isEmpty { return String(localized: "Bitte einen Kontonamen eingeben.") }
        if hasOpeningBalance, openingBalance == nil {
            return String(localized: "Bitte einen Anfangsbestand eingeben oder die Option ausschalten.")
        }
        return nil
    }

    var canSave: Bool { validationMessage == nil }

    func makeAccount() -> Account {
        var account = editing ?? Account(id: id, name: trimmedName, type: type, currency: currency, source: .manual)
        account.name = trimmedName
        account.type = type
        if canChangeCurrency { account.currency = currency }
        account.openingBalance = hasOpeningBalance ? openingBalance : nil
        account.openingBalanceDate = hasOpeningBalance ? openingBalanceDate : nil
        account.excludedFromTotal = excludedFromTotal
        account.isHiddenInList = isHiddenInList
        return account
    }
}
