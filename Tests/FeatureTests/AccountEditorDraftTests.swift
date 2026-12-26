import Foundation
import Testing

@testable import FinanceTracker

@Suite("AccountEditorDraft")
struct AccountEditorDraftTests {
    @Test("Neues Konto: Bargeld als Standard, Basiswährung, Name Pflicht")
    func newAccountDefaults() {
        var draft = AccountEditorDraft(baseCurrency: .eur)
        #expect(draft.type == .cash)
        #expect(draft.currency == .eur)
        #expect(draft.canChangeCurrency)
        #expect(!draft.canSave)
        #expect(draft.validationMessage == "Bitte einen Kontonamen eingeben.")

        draft.name = "  Geldbeutel "
        #expect(draft.canSave)
        let account = draft.makeAccount()
        #expect(account.name == "Geldbeutel")
        #expect(account.type == .cash)
        #expect(account.source == .manual)
        #expect(account.openingBalance == nil)
        #expect(account.isActive)
    }

    @Test("Anfangsbestand: eingeschaltet ohne Betrag ist ungültig, ausgeschaltet wird er entfernt")
    func openingBalanceValidation() {
        let stichtag = Date(timeIntervalSince1970: 1_790_000_000)
        var draft = AccountEditorDraft(baseCurrency: .eur, now: stichtag)
        draft.name = "Bargeld"
        draft.hasOpeningBalance = true
        #expect(!draft.canSave)
        #expect(draft.validationMessage?.contains("Anfangsbestand") == true)

        draft.openingBalance = Decimal(string: "120.50")
        #expect(draft.canSave)
        let account = draft.makeAccount()
        #expect(account.openingBalance == Decimal(string: "120.50"))
        #expect(account.openingBalanceDate == stichtag)

        var edit = AccountEditorDraft(editing: account, transactionCount: 0)
        #expect(edit.hasOpeningBalance)
        edit.hasOpeningBalance = false
        let cleared = edit.makeAccount()
        #expect(cleared.id == account.id)
        #expect(cleared.openingBalance == nil)
        #expect(cleared.openingBalanceDate == nil)
    }

    @Test("Währung bleibt fest bei Buchungen oder Bankquelle; Name und Typ bleiben änderbar")
    func currencyLock() {
        let bank = Account(name: "Giro", type: .checking, currency: .eur, source: .openBanking)
        var bankDraft = AccountEditorDraft(editing: bank, transactionCount: 0)
        #expect(!bankDraft.canChangeCurrency)
        bankDraft.currency = .usd
        bankDraft.name = "Hauptkonto"
        bankDraft.type = .savings
        let saved = bankDraft.makeAccount()
        #expect(saved.currency == .eur)
        #expect(saved.name == "Hauptkonto")
        #expect(saved.type == .savings)
        #expect(saved.source == .openBanking)

        let manual = Account(name: "Cash", type: .cash, currency: .eur, source: .manual)
        #expect(AccountEditorDraft(editing: manual, transactionCount: 3).canChangeCurrency == false)
        #expect(AccountEditorDraft(editing: manual, transactionCount: 0).canChangeCurrency)
    }

    @Test("„Nicht zum Gesamtstand zählen“ wird übernommen und wieder abgewählt")
    func excludedFromTotalToggle() {
        var draft = AccountEditorDraft(baseCurrency: .eur)
        draft.name = "Verrechnungskonto"
        #expect(!draft.excludedFromTotal)
        draft.excludedFromTotal = true
        let created = draft.makeAccount()
        #expect(created.excludedFromTotal)

        var editing = AccountEditorDraft(editing: created, transactionCount: 3)
        #expect(editing.excludedFromTotal)
        editing.excludedFromTotal = false
        #expect(!editing.makeAccount().excludedFromTotal)
    }

    @Test("Bearbeiten erst nach dem Laden: Mit Buchungen lässt sich die Währung nie ändern")
    @MainActor
    func detailOffersEditingOnlyWhenLoaded() async throws {
        let base = try AppDependencies.inMemory()
        let account = Account(name: "Geldbeutel", type: .cash, currency: .eur, source: .manual)
        try await base.accountRepository.upsert([account])
        try await base.transactionRepository.upsert([
            Transaction(accountID: account.id, source: .manual, amount: Money(amount: -5, currency: .eur))
        ])

        let failing = AccountDetailModel(
            account: account,
            dependencies: base.replacing(accounts: SwitchableAccountRepository(base: base.accountRepository, failsReads: true))
        )
        #expect(failing.editorDraft == nil)
        await failing.load()
        #expect(failing.loadState.failureMessage != nil)
        #expect(failing.editorDraft == nil)

        let loaded = AccountDetailModel(account: account, dependencies: base)
        await loaded.load()
        let draft = try #require(loaded.editorDraft)
        #expect(!draft.canChangeCurrency)
    }

    @Test("Zweimal speichern legt ein Konto nur einmal an")
    @MainActor
    func savingTwiceCreatesOneAccount() async throws {
        let dependencies = try AppDependencies.inMemory()
        var draft = AccountEditorDraft(baseCurrency: .eur)
        draft.name = "Geldbeutel"
        let model = AccountEditorModel(dependencies: dependencies, draft: draft)
        #expect(await model.save())
        #expect(await model.save())
        #expect(try await dependencies.accountRepository.accounts().count == 1)
    }
}
