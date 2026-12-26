import Foundation
import Testing

@testable import FinanceTracker

/// Der Review-Chip benennt den dominierenden Grund.
@Suite("ReviewChipLabel")
@MainActor
struct ReviewChipLabelTests {
    @Test("Dominanter Grund wird konkret benannt, weitere Prüfungen werden mitgezählt (Priorität: Kategorie → Transfer → Händler → Währung)")
    func dominantReasonLabels() {
        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 3, unknownMerchantCount: 1, transferCandidateCount: 2, foreignCurrencyCount: 0
        )) == "3 Transaktionen ohne Kategorie · +3 weitere")

        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 0, unknownMerchantCount: 1, transferCandidateCount: 2, foreignCurrencyCount: 0
        )) == "2 mögliche Umbuchungen · +1 weitere")

        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 0, unknownMerchantCount: 4, transferCandidateCount: 0, foreignCurrencyCount: 1
        )) == "4 unbekannte Händler · +1 weitere")

        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 0, unknownMerchantCount: 0, transferCandidateCount: 0, foreignCurrencyCount: 1
        )) == "1 Fremdwährungs-Transaktion")
    }

    @Test("Singular- und Leer-Formen")
    func singularAndEmpty() {
        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 1, unknownMerchantCount: 0, transferCandidateCount: 0, foreignCurrencyCount: 0
        )) == "1 Transaktion ohne Kategorie")

        #expect(DashboardView.reviewQueueLabel(for: ReviewSummary(
            uncategorizedCount: 0, unknownMerchantCount: 0, transferCandidateCount: 0, foreignCurrencyCount: 0
        )) == "Nichts zu prüfen")
    }
}
