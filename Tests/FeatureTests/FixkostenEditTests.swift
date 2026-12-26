import Foundation
import Testing

@testable import FinanceTracker

/// WP5 (§39): Fixkosten-Edit, typed Decimal, Persistenz vor Dismiss,
/// keine still ignorierten Invalid-Inputs.
@MainActor
@Suite("FixkostenEdit")
struct FixkostenEditTests {

    private func makeDependencies() throws -> AppDependencies {
        let store = try SwiftDataStore(inMemory: true)
        return AppDependencies.make(container: store.container, baseCurrency: .eur)
    }

    private func makeCommitment() -> RecurringCommitment {
        RecurringCommitment(
            name: "Miete",
            direction: .expense,
            cadence: .monthly,
            amountPolicy: .fixed,
            expectedAmount: Decimal(string: "985.00")!,
            currency: .eur,
            nextExpectedDate: nil,
            status: .active
        )
    }

    @Test("Kategorie eines Zahlungsplans bleibt erhalten, bis die Liste geladen ist")
    func categorySurvivesLoadingAndMissingOptions() async throws {
        let dependencies = try makeDependencies()
        let catalog = FinanceTracker.Category.defaultCatalog()
        let parents = Set(catalog.compactMap(\.parentID))
        let leaf = try #require(catalog.first { !parents.contains($0.id) })
        var plan = makeCommitment()
        plan.categoryID = leaf.id
        let model = FixkostenDetailModel(commitment: plan, dependencies: dependencies)
        #expect(model.leafCategories.isEmpty)
        #expect(model.categoryID == leaf.id)
        await model.load()
        #expect(model.categoryID == leaf.id)
        try await dependencies.categoryRepository.upsert(catalog)
        await model.load()
        #expect(model.leafCategories.contains { $0.id == leaf.id })
        #expect(model.categoryID == leaf.id)
    }

    @Test("Detail speichert nur gültige Beträge; Pausieren lässt offene Eingaben ungespeichert")
    func detailPersistsValidInputAndStatus() async throws {
        let dependencies = try makeDependencies()
        let commitment = makeCommitment()
        try await dependencies.recurringCommitmentRepository.upsert([commitment])
        let model = FixkostenDetailModel(commitment: commitment, dependencies: dependencies)

        // Ungültiger Betrag: auch der neue Name wird nicht gespeichert.
        model.name = "Miete (neu)"
        for invalid in [nil, 0] as [Decimal?] {
            model.amount = invalid
            #expect(await model.persist() == false)
        }
        var stored = try #require(await dependencies.recurringCommitmentRepository.commitments().first)
        #expect(stored.name == "Miete")
        #expect(stored.expectedAmount == Decimal(string: "985.00")!)

        model.amount = Decimal(string: "850.50")!
        #expect(await model.persist())
        #expect(model.actionError == nil)
        stored = try #require(await dependencies.recurringCommitmentRepository.commitments().first)
        #expect(stored.name == "Miete (neu)")
        #expect(stored.expectedAmount == Decimal(string: "850.50")!)

        model.name = "Ungespeicherter Name"
        await model.persistStatus(.paused)
        stored = try #require(await dependencies.recurringCommitmentRepository.commitments().first)
        #expect(stored.status == .paused)
        #expect(stored.name == "Miete (neu)")
    }

    @Test("Manuelle Einnahme übernimmt Richtung und ersten Eingangstermin")
    func manualIncomeKeepsDirectionAndDate() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = RecurringCommitmentDraft(
            name: "Gehalt",
            direction: .income,
            cadence: .monthly,
            categoryID: nil,
            nextExpectedDate: date,
            amount: 2_500
        )

        let commitment = draft.newCommitment(currency: .eur, now: .distantPast)

        #expect(commitment.direction == .income)
        #expect(commitment.nextExpectedDate == date)
        #expect(commitment.expectedAmount == 2_500)
        #expect(FixkostenPresentation.creationTitle(for: .income) == "Neue wiederkehrende Einnahme")
    }

    @Test("Pause ändert ausschließlich den Status")
    func pauseChangesOnlyStatus() {
        let commitment = makeCommitment()
        let paused = RecurringCommitmentDraft.changingStatus(
            in: commitment,
            to: .paused,
            now: .distantFuture
        )

        #expect(paused.status == .paused)
        #expect(paused.name == commitment.name)
        #expect(paused.direction == commitment.direction)
        #expect(paused.cadence == commitment.cadence)
        #expect(paused.categoryID == commitment.categoryID)
        #expect(paused.nextExpectedDate == commitment.nextExpectedDate)
        #expect(paused.expectedAmount == commitment.expectedAmount)
    }

    @Test("Detail-Draft speichert bearbeitete Richtung und Fälligkeit")
    func detailDraftAppliesDirectionAndDueDate() {
        let commitment = makeCommitment()
        let dueDate = Date(timeIntervalSince1970: 1_810_000_000)
        let draft = RecurringCommitmentDraft(
            name: "Mieteingang",
            direction: .income,
            cadence: .quarterly,
            categoryID: nil,
            nextExpectedDate: dueDate,
            amount: 900
        )

        let updated = draft.applying(to: commitment, now: .distantFuture)

        #expect(updated.direction == .income)
        #expect(updated.cadence == .quarterly)
        #expect(updated.nextExpectedDate == dueDate)
        #expect(updated.expectedAmount == 900)
    }

    @Test("Erkennungshinweis interpoliert Turnus und Anzahl")
    func suggestionSubtitleIsInterpolated() {
        #expect(FixkostenPresentation.suggestionSubtitle(
            cadence: "monatlich",
            occurrenceCount: 4
        ) == "monatlich · 4× erkannt")
    }

    @Test("Übersichtszeilen priorisieren Pausiert vor Paid-Status")
    func overviewStatusPriority() {
        var commitment = makeCommitment()
        commitment.status = .paused

        let row = FixkostenOverviewRow(
            commitment: commitment,
            isPaid: true,
            nextDate: nil
        )

        #expect(row.status == .paused)
        #expect(row.statusTitle == "Pausiert")
        #expect(row.signedAmount == -commitment.expectedAmount)
    }

    @Test("Fixkostenfilter trennt offene Ausgaben, bezahlte Einträge und Einnahmen")
    func overviewFilters() {
        let expense = FixkostenOverviewRow(
            commitment: makeCommitment(),
            isPaid: false,
            nextDate: nil
        )
        let paid = FixkostenOverviewRow(
            commitment: RecurringCommitment(
                name: "Versicherung",
                direction: .expense,
                cadence: .yearly,
                expectedAmount: 300,
                currency: .eur
            ),
            isPaid: true,
            nextDate: nil
        )
        let income = FixkostenOverviewRow(
            commitment: RecurringCommitment(
                name: "Gehalt",
                direction: .income,
                cadence: .monthly,
                expectedAmount: 2_500,
                currency: .eur
            ),
            isPaid: false,
            nextDate: nil
        )
        let rows = [expense, paid, income]

        #expect(FixkostenPresentation.filtered(rows, filter: .open, searchText: "").map(\.name) == ["Miete"])
        #expect(FixkostenPresentation.filtered(rows, filter: .paid, searchText: "").map(\.name) == ["Versicherung"])
        #expect(FixkostenPresentation.filtered(rows, filter: .income, searchText: "gehalt").map(\.name) == ["Gehalt"])
        #expect(income.signedAmount == 2_500)
    }
}
