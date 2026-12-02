import SwiftUI

struct TransactionRowView: View {
    /// Zweite Zeile unter dem Händlernamen.
    enum Detail {
        /// Kategorie der Buchung (Standard in Listen über mehrere Kategorien).
        case category
        /// Ursprünglicher Buchungstext der Bank (Listen einer einzelnen Kategorie).
        case description
        /// Eigener Zusatz der Seite, z. B. das Konto in einer Sammlung.
        case text(String)
    }

    let transaction: Transaction
    let category: Category?
    var detail: Detail = .category
    /// `false`, wenn die Liste bereits nach Tagen gegliedert ist.
    var showsDate = true
    /// iPhone: Farbe des Anfangsbuchstabens, wenn `category` bewusst fehlt
    /// (Liste einer einzelnen Kategorie).
    var markColor: Color?
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        #if os(iOS)
        iOSBody
        #else
        macBody
        #endif
    }

    #if os(iOS)
    /// iPhone: eine Zeile für jede Buchungsliste. Anfangsbuchstabe in der
    /// Pastellfarbe der Kategorie, Händler und eine Metazeile, Betrag
    /// rechts; „vorgemerkt“ nur als Uhr am Betrag.
    private var iOSBody: some View {
        HStack(spacing: AppSpacing.m) {
            InitialMark(name: transaction.effectiveMerchantName, color: markColor ?? category?.colorToken.pastel)
            VStack(alignment: .leading, spacing: 2) {
                Text(transaction.effectiveMerchantName)
                    .font(AppTypography.rowTitle)
                    .lineLimit(1)
                metaLine
                    .font(AppTypography.rowMeta)
                    .lineLimit(1)
            }
            // Trennlinien beginnen am Text, nicht am Avatar.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            HStack(spacing: 4) {
                if transaction.status == .pending {
                    Image(systemName: "clock")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(amountText)
                    .amountStyle()
                    .foregroundStyle(amountColor)
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder
    private var metaLine: some View {
        let date = showsDate ? AppDateFormatter.relativeShortDay(transaction.displayDate) : nil
        if category == nil, case .category = detail {
            // Aufforderung statt „Ohne Kategorie“.
            HStack(spacing: 4) {
                Text("Kategorie wählen").foregroundStyle(Color.accentColor)
                if let date { Text(verbatim: "· \(date)").foregroundStyle(.secondary) }
            }
        } else {
            Text([detailText, date].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(.secondary)
        }
    }

    private var amountText: String {
        PrivacyAwareMoney.signed(transaction.amount, privacy: privacyState)
    }

    private var amountColor: Color {
        if privacyState.hidesAmounts || transaction.status == .pending { return .secondary }
        return transaction.amount.isPositive ? AppPalette.positive : .primary
    }
    #endif

    private var macBody: some View {
        HStack(spacing: AppSpacing.m) {
            MerchantAvatar(
                merchantName: transaction.effectiveMerchantName,
                categorySymbol: category?.systemIconName,
                categoryColor: category?.colorToken.color,
                size: 36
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
                            PendingLabel()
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
        case .text(let text):
            return text
        }
    }

    private var accessibilityText: String {
        let categoryName = category?.name ?? Category.uncategorizedDisplayName
        let base = "\(transaction.effectiveMerchantName), \(categoryName), \(PrivacyAwareMoney.accessibilityLabel(transaction.amount, privacy: privacyState, signed: true))"
        return transaction.status == .pending ? base + ", " + String(localized: "vorgemerkt") : base
    }
}

/// „Vorgemerkt“: ruhiger Hinweis statt Warnfarbe. Eine offene Buchung ist
/// der Normalfall vor der Buchung, kein Problem.
struct PendingLabel: View {
    var body: some View {
        #if os(iOS)
        Label("Vorgemerkt", systemImage: "clock")
            .labelStyle(.titleAndIcon)
            .imageScale(.small)
            .foregroundStyle(.secondary)
        #else
        Text("Vorgemerkt")
            .foregroundStyle(AppPalette.warning)
        #endif
    }
}
