import Foundation
import Testing

@testable import FinanceTracker

/// Der Demo-Datensatz ist die Grundlage für UI/UX-Durchläufe und
/// README-Screenshots. Er muss die Zustände enthalten, in denen Layoutfehler
/// sichtbar werden; fehlt einer, fällt ein Fehler dort nie auf.
@Suite("DemoDataCoverage")
struct DemoDataCoverageTests {
    private let data = DemoDataFactory.make()

    @Test("Buchungen: vorgemerkt, ohne Kategorie, Fremdwährung, Einnahme, Bargeld")
    func transactionStates() {
        let transactions = data.transactions
        #expect(transactions.contains { $0.status == .pending })
        #expect(transactions.contains { $0.categoryID == nil })
        #expect(transactions.contains { $0.amount.currency != .eur })
        #expect(transactions.contains { $0.amount.amount > 0 })
        #expect(transactions.contains { $0.paymentMethod == .cash })
    }

    @Test("Wiederkehrend: bestätigte Zahlungspläne und mehrere offene Vorschläge")
    func recurringStates() {
        #expect(data.commitments.contains { $0.direction == .expense })
        #expect(data.commitments.contains { $0.direction == .income })
        let confirmed = Set(data.commitments.compactMap(\.merchantKey))
        let detected = RecurringPaymentsDetector().detect(transactions: data.transactions)
        let suggestions = detected.filter {
            !confirmed.contains(RecurringMerchantIdentity(accountID: $0.accountID, merchantKey: $0.merchantKey).persistedKey)
        }
        // Bestätigte Zahlungspläne tauchen nicht zusätzlich als Vorschlag auf.
        #expect(detected.count - suggestions.count == 1)
        // Mindestens zwei: einer lässt sich im UI-Durchlauf ausblenden,
        // der andere bleibt als offener Vorschlag sichtbar.
        #expect(suggestions.count >= 2)
    }

    @Test("Budgets und Sammlungen in verschiedenen Zuständen")
    func planningStates() {
        #expect(data.budgets.count >= 2)
        let now = Date()
        let collections = data.transactionCollections
        #expect(collections.contains { $0.startDate <= now && now < $0.endDateExclusive })
        #expect(collections.contains { $0.startDate > now })
        #expect(collections.contains { $0.endDateExclusive <= now })
    }

    @Test("Drilldowns: Top-Händler mit Erstattung und Fremdwährungskauf")
    func drilldownStates() {
        let amazon = data.transactions.filter { $0.merchantDisplayName == "Amazon" }
        #expect(amazon.contains { $0.kind == .refund && $0.amount.amount > 0 && $0.categoryID == Category.shopping.id })
        #expect(amazon.contains { $0.kind == .purchase && $0.amount.amount < 0 && $0.amount.currency != .eur })
    }

    @Test("Prüfliste: mehrere Verlauf-Vorschläge und ein Eintrag ohne Vorschlag")
    func reviewSuggestionStates() {
        // Wie beim Laden: System- und Branchenwort-Regeln kategorisieren
        // zuerst; nur was danach offen bleibt, erscheint in der Prüfliste.
        let assignable = Set(CategoryHierarchy().assignableCategories(in: data.categories).map(\.id))
        let systemRules = CategoryRuleEngine().compile(CategoryRule.defaultCatalog(), assignableCategoryIDs: assignable)
        let applied = data.transactions.map { transaction -> Transaction in
            var copy = transaction
            systemRules.apply(to: &copy)
            return copy
        }
        let uncategorized = applied.filter { $0.categoryID == nil }
        let history = applied.filter { $0.categoryID != nil }
        let suggestions = CategorySuggestionService().suggestions(
            uncategorized: uncategorized,
            history: history,
            categories: data.categories
        )
        // Zwei, damit „Alle Vorschläge übernehmen" erscheint.
        #expect(suggestions.count >= 2)
        #expect(uncategorized.contains { suggestions[$0.id] == nil })
    }

    @Test("Import-Verlauf: Batch mit Duplikat und gespeicherten Zeilengründen")
    func importHistoryStates() throws {
        let batch = try #require(data.importBatches.first { $0.failedCount > 0 })
        #expect(batch.rowIssues.count == batch.failedCount)
        #expect(batch.duplicateCount > 0)
        #expect(batch.totalRows == batch.importedCount + batch.updatedCount + batch.duplicateCount + batch.failedCount)
        let imported = data.transactions.filter { $0.importBatchID == batch.id }
        #expect(Set(imported.map(\.id)) == Set(batch.mutations.map(\.transactionID)))
        #expect(imported.count == batch.importedCount)
        try SDImportBatchEntity.validateMutations(of: batch)
    }

    @Test("Konten: getrenntes Konto mit Transaktionen und ein löschbares importiertes Konto")
    func accountLifecycleStates() {
        let withTransactions = Set(data.transactions.map(\.accountID))
        #expect(data.accounts.contains { !$0.isActive && withTransactions.contains($0.id) })
        #expect(data.accounts.contains {
            $0.isActive && [.manual, .csvImport].contains($0.source) && $0.connectionID == nil && withTransactions.contains($0.id)
        })
        // Keine aktive Verbindung: Aktualisieren liefe über Enable Banking.
        #expect(data.accounts.allSatisfy { $0.connectionID == nil })
    }

    @Test("Kontostände: Bank heute, älterer Auszug, Anfangsbestand, Fremdwährung, ohne Stand")
    func balanceStates() {
        let accounts = data.accounts
        let now = Date()
        #expect(accounts.contains { $0.reportedBalance?.source == .bank && now.timeIntervalSince($0.reportedBalance!.asOf) < 86_400 })
        #expect(accounts.contains { $0.reportedBalance?.source == .file && now.timeIntervalSince($0.reportedBalance!.asOf) > 3 * 86_400 })
        #expect(accounts.contains { $0.openingBalance != nil })
        #expect(accounts.contains { $0.reportedBalance != nil && $0.currency != .eur })
        #expect(accounts.contains { $0.isActive && $0.reportedBalance == nil && $0.openingBalance == nil })
        #expect(accounts.contains { ($0.reportedBalance?.amount.amount ?? 0) < 0 })
    }
}
