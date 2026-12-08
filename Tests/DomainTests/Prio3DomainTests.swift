import Foundation
import Testing

@testable import FinanceTracker

/// Prio 3 (Konsistenz-Audit, Domain): Budget-Tag-Scope, Vorzeichen von
/// Kauf/Gebühr, deterministische Pending→Booked-Reconciliation.
@Suite("Prio3 Domain-Konsistenz")
struct Prio3DomainTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private var period: DateInterval {
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let end = calendar.date(byAdding: .month, value: 1, to: start)!
        return DateInterval(start: start, end: end)
    }

    private func day(_ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour))!
    }

    private func expense(
        _ amount: Decimal,
        kind: TransactionKind = .purchase,
        categoryID: UUID? = nil,
        tagIDs: [UUID]? = nil,
        day: Int = 10
    ) -> Transaction {
        Transaction(
            accountID: UUID(),
            source: .demo,
            kind: kind,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: self.day(day),
            rawMerchantName: "Shop",
            categoryID: categoryID,
            tagIDs: tagIDs
        )
    }

    // MARK: - 1. Budget-Tag-Scope

    @Test("Budget mit Tags zählt nur Buchungen mit passendem effektiven Tag")
    func budgetTagScopeFiltersByEffectiveTags() {
        let categoryID = UUID()
        let vacation = UUID()
        let other = UUID()
        let budget = Budget(name: "Urlaub", amount: 500, categoryIDs: [categoryID], tagIDs: [vacation])

        let tagged = expense(-40, categoryID: categoryID)
        let untagged = expense(-30, categoryID: categoryID)
        let otherTag = expense(-20, categoryID: categoryID, tagIDs: [other])
        let multi = expense(-10, categoryID: categoryID, tagIDs: [other, vacation])

        // Tags kommen aus der Annotation (effektive Semantik, Regel 27/28).
        let effective = EffectiveTransactionResolver().applying(
            annotations: [TransactionAnnotation(transactionID: tagged.id, tagIDs: [vacation])],
            to: [tagged, untagged, otherTag, multi]
        )

        let result = BudgetContributionCalculator().result(
            budget: budget,
            transactions: effective,
            splitLines: [],
            period: period,
            calendar: calendar
        )

        #expect(Set(result.contributions.map(\.transactionID)) == [tagged.id, multi.id])
        #expect(BudgetContributionCalculator().total(result.contributions) == 50)

        // Ohne Tag-Scope zählen alle vier.
        var unscoped = budget
        unscoped.tagIDs = []
        let all = BudgetContributionCalculator().contributions(
            budget: unscoped, transactions: effective, splitLines: [], period: period, calendar: calendar
        )
        #expect(all.count == 4)
    }

    @Test("Tag-Scope gilt auch für Split-Zeilen über die Eltern-Buchung")
    func budgetTagScopeAppliesToSplitParents() {
        let categoryID = UUID()
        let tag = UUID()
        let budget = Budget(name: "Projekt", amount: 100, categoryIDs: [categoryID], tagIDs: [tag])
        let taggedParent = expense(-60, tagIDs: [tag])
        let plainParent = expense(-60)
        let lines = [
            TransactionSplitLine(parentTransactionID: taggedParent.id, amount: 60, categoryID: categoryID),
            TransactionSplitLine(parentTransactionID: plainParent.id, amount: 60, categoryID: categoryID)
        ]

        let contributions = BudgetContributionCalculator().contributions(
            budget: budget,
            transactions: [taggedParent, plainParent],
            splitLines: lines,
            period: period,
            calendar: calendar
        )

        #expect(contributions.map(\.transactionID) == [taggedParent.id])
        #expect(contributions.first?.amount == 60)
    }

    @Test("Forecast: Tags trennen Budget-Scopes nie (keine Doppelreservation)")
    func forecastTagScopes() {
        let categoryID = UUID()
        let lhs = Budget(name: "A", amount: 80, categoryIDs: [categoryID], tagIDs: [UUID()])
        let rhs = Budget(name: "B", amount: 120, categoryIDs: [categoryID], tagIDs: [UUID()])
        // Disjunkte Tag-Mengen: eine Buchung kann beide Tags tragen.
        #expect(ForecastService.scopesOverlap(lhs, rhs))
        // Konten bleiben ein sicherer Trenner.
        var lhsAccount = lhs
        lhsAccount.accountIDs = [UUID()]
        var rhsAccount = rhs
        rhsAccount.accountIDs = [UUID()]
        #expect(!ForecastService.scopesOverlap(lhsAccount, rhsAccount))

        let now = day(15)
        let snapshot = ForecastService().forecast(
            period: period,
            transactions: [],
            budgets: [lhs, rhs],
            budgetProgresses: [
                BudgetProgress(budget: lhs, spent: 0, currency: .eur, period: period),
                BudgetProgress(budget: rhs, spent: 0, currency: .eur, period: period)
            ],
            commitments: [],
            baseCurrency: .eur,
            calendar: calendar,
            now: now
        )
        // Ein gemeinsamer Umschlag: max(80, 120), nicht 200.
        #expect(snapshot.remainingBudgetReservation == 120)
    }

    // MARK: - 2. Kauf/Gebühr mit positivem Betrag

    @Test("Gutschrift mit Typ Kauf/Gebühr mindert Ausgaben in Summe, Aufschlüsselung und Budget gleich")
    func positivePurchaseAgreesEverywhere() {
        let policy = CashflowPolicy()
        let categoryID = UUID()
        let purchase = expense(-50, categoryID: categoryID)
        let reversal = expense(20, kind: .purchase, categoryID: categoryID)
        let feeReversal = expense(5, kind: .fee, categoryID: categoryID)

        #expect(policy.contribution(for: reversal) == .spending(-20))
        #expect(policy.contribution(for: feeReversal) == .spending(-5))
        #expect(policy.netSpendingContribution(reversal) == -20)
        // Zeilenlisten/Prüfliste: wie eine Erstattung keine Belastung.
        #expect(!policy.countsTowardBreakdowns(reversal))
        #expect(!policy.countsTowardBreakdowns(feeReversal))

        let category = Category(id: categoryID, name: "Test", systemIconName: "cart")
        let snapshot = AnalyticsCalculator(baseCurrency: .eur).snapshot(
            transactions: [purchase, reversal, feeReversal],
            categories: [category],
            calendar: calendar
        )
        #expect(snapshot.totalSpending == 25)
        #expect(snapshot.totalIncome == 0)
        let categoryTotal = snapshot.spendingByCategory.first { $0.categoryID == categoryID }?.amount
        #expect(categoryTotal == snapshot.totalSpending)

        let budget = Budget(name: "Test", amount: 100, categoryIDs: [categoryID])
        let budgetTotal = BudgetContributionCalculator().total(
            BudgetContributionCalculator().contributions(
                budget: budget,
                transactions: [purchase, reversal, feeReversal],
                splitLines: [],
                period: period,
                calendar: calendar
            )
        )
        #expect(budgetTotal == snapshot.totalSpending)
    }

    // MARK: - 5. Pending → Booked

    private let accountID = UUID()

    private func pending(day: Int, hour: Int = 9, amount: Decimal = -18.30, merchant: String? = "REWE") -> Transaction {
        Transaction(
            accountID: accountID,
            source: .openBanking,
            status: .pending,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            authorizedAt: self.day(day, hour: hour),
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    private func booked(day: Int, amount: Decimal = -18.30, merchant: String? = "REWE") -> Transaction {
        Transaction(
            accountID: accountID,
            source: .openBanking,
            status: .booked,
            kind: .purchase,
            amount: Money(amount: amount, currency: .eur),
            bookedAt: self.day(day),
            rawMerchantName: merchant,
            merchantDisplayName: merchant
        )
    }

    @Test("Zwei Kandidaten: der nächste nach Datum gewinnt, unabhängig von der Reihenfolge")
    func closestCandidateWins() {
        let reconciler = PendingBookedReconciler()
        let far = pending(day: 5)
        let near = pending(day: 9)
        let incoming = booked(day: 10)

        #expect(reconciler.findTarget(for: incoming, among: [far, near])?.id == near.id)
        #expect(reconciler.findTarget(for: incoming, among: [near, far])?.id == near.id)

        // Bei gleichem Datum gewinnt die kleinere Betragsdifferenz.
        let offByCent = pending(day: 9, amount: -18.31)
        #expect(reconciler.findTarget(for: incoming, among: [offByCent, near])?.id == near.id)
    }

    @Test("Identische Vormerkungen werden stabil 1:1 gepaart")
    func identicalPendingsPairStably() {
        let reconciler = PendingBookedReconciler()
        let first = pending(day: 9)
        let second = pending(day: 9)
        let incoming = [booked(day: 10), booked(day: 10)]

        func pairing(_ candidates: [Transaction]) -> [UUID] {
            var available = candidates
            var targets: [UUID] = []
            for booked in incoming {
                guard let target = reconciler.findTarget(for: booked, among: available) else { continue }
                targets.append(target.id)
                available.removeAll { $0.id == target.id }
            }
            return targets
        }

        let forward = pairing([first, second])
        let backward = pairing([second, first])
        #expect(forward.count == 2)
        #expect(Set(forward) == [first.id, second.id])
        #expect(forward == backward)
    }

    @Test("Leerer Händler ist kein Ähnlichkeitssignal")
    func emptyMerchantIsNotPositiveSignal() {
        let reconciler = PendingBookedReconciler()
        let unknown = pending(day: 10, merchant: nil)
        let knownSimilar = pending(day: 7)
        let incoming = booked(day: 10)

        // Bestätigter Händler schlägt den (näheren) unbekannten.
        #expect(reconciler.findTarget(for: incoming, among: [unknown, knownSimilar])?.id == knownSimilar.id)
        // Ohne bestätigten Händler nur bei exakt gleichem Betrag.
        #expect(reconciler.findTarget(for: incoming, among: [unknown])?.id == unknown.id)
        let offByCent = pending(day: 10, amount: -18.31, merchant: nil)
        #expect(reconciler.findTarget(for: incoming, among: [offByCent]) == nil)
        let emptyString = pending(day: 10, amount: -18.31, merchant: "  ")
        #expect(reconciler.findTarget(for: incoming, among: [emptyString]) == nil)
        // Ein anderer Händler bleibt ausgeschlossen.
        #expect(reconciler.findTarget(for: incoming, among: [pending(day: 10, merchant: "ALDI")]) == nil)
    }
}
