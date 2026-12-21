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
    /// Gegenwert des Originals, wenn diese Liste in Basiswährung summiert.
    var convertedAmount: Money?
    /// iPhone: Farbe des Anfangsbuchstabens, wenn `category` bewusst fehlt
    /// (Liste einer einzelnen Kategorie).
    var markColor: Color?
    @Environment(PrivacyPresentationState.self) private var privacyState
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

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
    /// rechts. Abweichende Status stehen als Text unter dem Betrag. Bei barrierefreien
    /// Schriftgrößen steht der Betrag unter dem Namen, Name und Metazeile
    /// dürfen umbrechen, statt abgeschnitten zu werden.
    private var iOSBody: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stackedIOSBody
            } else {
                compactIOSBody
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var compactIOSBody: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.m) {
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
            amountLabel
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var stackedIOSBody: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.m) {
            InitialMark(name: transaction.effectiveMerchantName, color: markColor ?? category?.colorToken.pastel)
            VStack(alignment: .leading, spacing: 4) {
                Text(transaction.effectiveMerchantName)
                    .font(AppTypography.rowTitle)
                    .fixedSize(horizontal: false, vertical: true)
                metaLine(stacked: true)
                    .font(AppTypography.rowMeta)
                    .fixedSize(horizontal: false, vertical: true)
                amountLabel
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var amountLabel: some View {
        VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
            Text(amountText)
                .amountStyle()
                .strikethrough(!transaction.status.isEffective)
                .foregroundStyle(amountColor)
            if transaction.status != .booked {
                Text(transaction.status.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            conversionLine
        }
    }

    private var metaLine: some View { metaLine(stacked: false) }

    /// `stacked`: Aufforderung und Datum untereinander, damit beide bei
    /// großer Schrift vollständig lesbar bleiben.
    @ViewBuilder
    private func metaLine(stacked: Bool) -> some View {
        let date = showsDate ? AppDateFormatter.relativeShortDay(transaction.displayDate) : nil
        if category == nil, case .category = detail {
            // Aufforderung statt „Ohne Kategorie“.
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                : AnyLayout(HStackLayout(spacing: 4))
            layout {
                Text("Kategorie wählen").foregroundStyle(Color.accentColor)
                if let date {
                    Text(verbatim: stacked ? date : "· \(date)").foregroundStyle(.secondary)
                }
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
        if privacyState.hidesAmounts || !transaction.status.isEffective { return .secondary }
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
                    .strikethrough(!transaction.status.isEffective)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if transaction.status != .booked || showsDate {
                    HStack(spacing: 4) {
                        if transaction.status != .booked {
                            Text(transaction.status.displayName)
                                .foregroundStyle(.secondary)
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
                conversionLine
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var conversionLine: some View {
        if let convertedAmount {
            Text("Umgerechnet \(PrivacyAwareMoney.signed(convertedAmount, privacy: privacyState))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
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
        [
            transaction.effectiveMerchantName,
            PrivacyAwareMoney.accessibilityLabel(transaction.amount, privacy: privacyState, signed: true),
            convertedAmount.map { String(localized: "Umgerechnet \(PrivacyAwareMoney.accessibilityLabel($0, privacy: privacyState, signed: true))") },
            transaction.status == .booked ? nil : transaction.status.displayName,
            detailText,
            showsDate ? AppDateFormatter.day(transaction.displayDate) : nil
        ].compactMap { $0 }.joined(separator: ", ")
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
