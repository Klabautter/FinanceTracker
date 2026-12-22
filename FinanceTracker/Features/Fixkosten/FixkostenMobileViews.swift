#if os(iOS)
import SwiftUI

/// Kopf von Wiederkehrend (iPhone): Ist dieser Monat durch? Eine Zahl ohne
/// Karte, ein Fortschrittsbalken, eine Kontextzeile.
struct RecurringHeadline: View {
    let model: FixkostenModel
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        let progress = model.monthProgress
        VStack(alignment: .leading, spacing: 4) {
            (model.openTotal > 0
                ? Text("Noch offen im \(Date(), format: .dateTime.month(.wide))")
                : Text(Date(), format: .dateTime.month(.wide)))
                .font(.body)
                .foregroundStyle(.secondary)
            if model.openTotal > 0 {
                HeroAmountText(value: model.openTotal, currency: model.currency)
            } else if progress.due == 0 {
                // Nichts fällig ist nicht „alles bezahlt“.
                Text("Nichts fällig")
                    .font(AppTypography.largeMetric)
                    .padding(.vertical, 4)
            } else {
                HStack(spacing: AppSpacing.s) {
                    Text("Alles bezahlt")
                    Image(systemName: "checkmark.circle.fill")
                        .imageScale(.small)
                        .foregroundStyle(AppPalette.positive)
                }
                    .font(AppTypography.largeMetric)
                    .padding(.vertical, 4)
            }
            if progress.due > 0 {
                HStack(spacing: AppSpacing.s) {
                    FinanceProgressBar(
                        fraction: Double(progress.paid) / Double(progress.due),
                        tone: .positive,
                        height: 6
                    )
                    Text("\(progress.paid) von \(progress.due) erledigt")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .padding(.top, AppSpacing.xs)
            }
            Text(contextLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var contextLine: String {
        let expenses = String(localized: "Ø \(money(model.monthlyTotal)) pro Monat")
        guard model.incomeTotal > 0 else { return expenses }
        return String(localized: "\(expenses) · \(money(model.incomeTotal)) Eingänge")
    }

    private func money(_ value: Decimal) -> String {
        PrivacyAwareMoney.wholeString(value, currency: model.currency, privacy: privacyState)
    }
}

/// Zeile eines wiederkehrenden Eintrags (iPhone): Anfangsbuchstabe in der
/// Kategoriefarbe, Name, optional Termin/Turnus, ganzer Betrag.
struct RecurringPlanRow: View {
    let item: FixkostenPresentation.MobileItem
    let group: FixkostenPresentation.MobileGroup
    let category: Category?
    /// `false`, wenn das Datum bereits über einer Tagesgruppe steht.
    var showsDate: Bool = true
    @Environment(PrivacyPresentationState.self) private var privacyState

    private var commitment: RecurringCommitment { item.row.commitment }
    private var isIncome: Bool { commitment.direction == .income }
    private var isSettled: Bool { group == .done || group == .paused }

    var body: some View {
        HStack(spacing: AppSpacing.m) {
            InitialMark(name: commitment.name, color: CategoryColorToken.planToken(category: category, direction: commitment.direction)?.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(commitment.name)
                    .font(AppTypography.rowTitle)
                    .foregroundStyle(isSettled ? Color.secondary : Color.primary)
                    .lineLimit(1)
                if let meta {
                    Text(meta)
                        .font(AppTypography.rowMeta)
                        .foregroundStyle(group == .overdue ? AppPalette.warning : Color.secondary)
                        .lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            if group == .done {
                Image(systemName: "checkmark")
                    .font(AppTypography.sectionSubtitle.weight(.semibold))
                    .foregroundStyle(AppPalette.positive)
                    .accessibilityHidden(true)
            }
            Text(amount)
                .amountStyle()
                .foregroundStyle(isSettled ? Color.secondary : (isIncome && !privacyState.hidesAmounts ? AppPalette.positive : Color.primary))
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// Kleine Beträge mit Cent anzeigen, damit aus einem Abo nicht „−0 €“ wird.
    private var amount: String {
        let value = commitment.expectedAmount
        let magnitude = value < 0 ? -value : value
        let text = magnitude > 0 && magnitude < 1
            ? PrivacyAwareMoney.decimalString(magnitude, currency: commitment.currency, privacy: privacyState)
            : PrivacyAwareMoney.wholeString(magnitude, currency: commitment.currency, privacy: privacyState)
        guard !privacyState.hidesAmounts, magnitude != 0 else { return text }
        return (isIncome ? "+" : MoneyFormatter.minusSign) + text
    }

    /// Nur, was vom Normalfall abweicht: Termin, seltener Turnus, Status.
    private var meta: String? {
        let cadence = commitment.cadence == .monthly ? nil : commitment.cadence.displayName
        switch group {
        case .overdue:
            return String(localized: "überfällig seit \(item.date.map { AppDateFormatter.relativeShortDay($0) } ?? "–")")
        case .done:
            return isIncome ? String(localized: "eingegangen") : String(localized: "bezahlt")
        case .paused:
            return String(localized: "pausiert")
        case .thisWeek, .later, .other:
            guard showsDate else { return cadence }
            let date = item.date.map { AppDateFormatter.relativeShortDay($0) } ?? String(localized: "kein Termin")
            return [date, cadence].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// Erkannte, noch nicht übernommene Zahlung (Plan-Tab): dieselbe Zeile wie
/// ein Eintrag, der Turnus statt eines Termins, der Betrag zurückgenommen.
struct RecurringSuggestionRow: View {
    let series: RecurringSeries
    let category: Category?
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        HStack(spacing: AppSpacing.m) {
            InitialMark(name: series.displayName, color: category?.colorToken.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(series.displayName)
                    .font(AppTypography.rowTitle)
                    .lineLimit(1)
                Text(series.cadence.displayName)
                    .font(AppTypography.rowMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: AppSpacing.s)
            Text(PrivacyAwareMoney.string(Money(amount: series.medianAmount, currency: series.currency), privacy: privacyState))
                .amountStyle()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Erkannte Wiederkehrende als Stapel prüfen (iPhone): vor dem Übernehmen
/// sieht man Betrag, Turnus, letzten Termin und wählt die Kategorie.
/// Ausgeblendete lassen sich zurückholen.
struct RecurringSuggestionReviewSheet: View {
    let model: FixkostenModel
    /// Der angetippte Vorschlag steht zuerst; danach folgen die übrigen.
    var startID: RecurringSeries.ID?
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState
    @State private var categoryChoice: [String: UUID?] = [:]
    @State private var confirmCount = 0

    var body: some View {
        NavigationStack {
            Form {
                // Im Blatt selbst: Auf der Seite dahinter sähe man ihn nicht.
                if let actionError = model.actionError {
                    Section {
                        InlineNotice(message: actionError, tone: .critical, onDismiss: { model.dismissActionError() })
                    }
                }
                if let series = model.suggestions.first(where: { $0.id == startID }) ?? model.suggestions.first {
                    Section {
                        suggestionCard(series)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                    } header: {
                        if model.suggestions.count > 1 {
                            Text("Noch \(model.suggestions.count) Vorschläge")
                        }
                    }
                } else {
                    Section {
                        VStack(alignment: .leading, spacing: AppSpacing.s) {
                            Text("Keine neuen Vorschläge")
                                .font(AppTypography.groupTitle)
                            Text("Ab drei Zahlungen in gleichem Abstand schlägt die App einen Zahlungsplan vor.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, AppSpacing.s)
                        .accessibilityElement(children: .combine)
                    }
                }
                if !model.hiddenSuggestions.isEmpty {
                    Section("Ausgeblendete Vorschläge") {
                        ForEach(model.hiddenSuggestions) { series in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(series.displayName).font(AppTypography.rowTitle)
                                    Text(PrivacyAwareMoney.string(Money(amount: series.medianAmount, currency: series.currency), privacy: privacyState))
                                        .font(AppTypography.rowMeta)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Zurückholen") {
                                    Task { await model.restoreSuggestion(series) }
                                }
                                .secondaryActionStyle()
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .financeFormStyle()
            .navigationTitle("Vorschläge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
            .sensoryFeedback(.success, trigger: confirmCount)
            .animation(.snappy, value: model.suggestions.map(\.id))
        }
    }

    private func suggestionCard(_ series: RecurringSeries) -> some View {
        let selected = categoryChoice[series.id] ?? series.categoryID
        let category = selected.flatMap { id in model.assignableCategories.first { $0.id == id } }
        return VStack(alignment: .leading, spacing: AppSpacing.m) {
            // Kopf wie auf den Detailseiten: Name als leise Zeile, der
            // Betrag groß, darunter Turnus, letzter Termin und Konto.
            PlainDetailHero(
                label: series.displayName,
                amount: PrivacyAwareMoney.string(Money(amount: series.medianAmount, currency: series.currency), privacy: privacyState),
                status: subtitle(series)
            )
            Menu {
                Button("Ohne Kategorie") { categoryChoice[series.id] = .some(nil) }
                ForEach(model.assignableCategories) { option in
                    Button {
                        categoryChoice[series.id] = option.id
                    } label: {
                        CategoryMenuLabel(category: option)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if let category {
                        CategoryDot(category: category)
                        Text(category.name).foregroundStyle(Color(uiColor: .label))
                    } else {
                        Text("Kategorie wählen").foregroundStyle(AppPalette.brand)
                    }
                    Image(systemName: "chevron.up.chevron.down").font(AppTypography.metadata).foregroundStyle(.tertiary)
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(AppPalette.sunken))
            }
            .accessibilityLabel("Kategorie für \(series.displayName)")
            HStack(spacing: AppSpacing.m) {
                Button {
                    Task { await model.dismissSuggestion(series) }
                } label: {
                    Text("Ausblenden").frame(maxWidth: .infinity)
                }
                .secondaryActionStyle()
                Button {
                    Task {
                        await model.confirmSuggestion(series, categoryID: selected)
                        confirmCount += 1
                    }
                } label: {
                    Text("Übernehmen").frame(maxWidth: .infinity)
                }
                .primaryActionStyle()
            }
            .controlSize(.large)
        }
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        .padding(.vertical, AppSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subtitle(_ series: RecurringSeries) -> String {
        var parts = [series.cadence.displayName]
        if let last = series.occurrences.max() {
            parts.append(String(localized: "zuletzt \(AppDateFormatter.relativeShortDay(last))"))
        }
        parts.append(model.accountLabel(for: series))
        return parts.joined(separator: " · ")
    }
}
#endif
