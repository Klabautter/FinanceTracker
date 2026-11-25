import SwiftUI

struct TransactionRowView: View {
    /// Zweite Zeile unter dem Händlernamen.
    enum Detail {
        /// Kategorie der Buchung (Standard in Listen über mehrere Kategorien).
        case category
        /// Ursprünglicher Buchungstext der Bank (Listen einer einzelnen Kategorie).
        case description
    }

    let transaction: Transaction
    let category: Category?
    var detail: Detail = .category
    /// `false`, wenn die Liste bereits nach Tagen gegliedert ist.
    var showsDate = true

    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        HStack(spacing: AppSpacing.m) {
            IconTile(
                systemName: category?.systemIconName ?? "tag",
                color: category?.colorToken.color ?? .gray,
                size: 34
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(transaction.effectiveMerchantName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let detailText {
                    Text(detailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            // Text vor dem Abstandhalter bedienen, sonst bekommt er nur die
            // halbe Restbreite und wird trotz Platz gekürzt.
            .layoutPriority(1)

            Spacer(minLength: AppSpacing.s)

            VStack(alignment: .trailing, spacing: 2) {
                MoneyText(money: transaction.amount, signed: true)
                    .font(AppTypography.amount)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if transaction.status == .pending || showsDate {
                    HStack(spacing: 4) {
                        if transaction.status == .pending {
                            Text("Vorgemerkt")
                                .foregroundStyle(AppPalette.warning)
                        }
                        if showsDate {
                            Text(AppDateFormatter.weekdayDay(transaction.displayDate))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var detailText: String? {
        switch detail {
        case .category:
            return category?.name ?? Category.uncategorizedDisplayName
        case .description:
            guard let raw = transaction.rawDescription, raw != transaction.effectiveMerchantName else { return nil }
            return raw
        }
    }

    private var accessibilityText: String {
        let categoryName = category?.name ?? Category.uncategorizedDisplayName
        return "\(transaction.effectiveMerchantName), \(categoryName), \(PrivacyAwareMoney.accessibilityLabel(transaction.amount, privacy: privacyState, signed: true))"
    }
}
