import SwiftUI

/// Texte zum Plan-Betrag, gleich für iPhone, Mac und Kurzbefehl.
@MainActor
enum SpendingPlanPresentation {
    static func caption(_ plan: SpendingPlan) -> String {
        let month = plan.period.interval.start.formatted(.dateTime.month(.wide))
        guard plan.amount != nil else {
            return plan.spent < 0
                ? String(localized: "Mehr erstattet als ausgegeben")
                : String(localized: "Im \(month) ausgegeben")
        }
        if plan.isOverAmount {
            return plan.open > 0
                ? String(localized: "Mit offenen Zahlungen drüber")
                : String(localized: "Mehr ausgegeben als geplant")
        }
        switch plan.period.kind {
        case .calendarMonth:
            return String(localized: "Im \(month) noch frei")
        case .salary(let payday?):
            return String(localized: "Frei bis zum Gehalt am \(payday.formatted(.dateTime.day().month(.abbreviated)))")
        case .salary(nil):
            return String(localized: "Frei bis zum Gehalt")
        }
    }

    /// Die große Zahl: nie negativ, die Beschriftung nennt die Richtung.
    static func headline(_ plan: SpendingPlan) -> Decimal {
        abs(plan.free ?? plan.spent)
    }

    static func money(_ value: Decimal, currency: CurrencyCode, privacy: PrivacyPresentationState) -> String {
        value != 0 && abs(value) < 1
            ? PrivacyAwareMoney.decimalString(value, currency: currency, privacy: privacy)
            : PrivacyAwareMoney.wholeString(value, currency: currency, privacy: privacy)
    }

    static func perDay(_ plan: SpendingPlan, currency: CurrencyCode, privacy: PrivacyPresentationState) -> String? {
        guard !privacy.hidesAmounts, let free = plan.free, free > 0, plan.daysRemaining >= 3,
              let daily = plan.freePerDay else { return nil }
        return String(localized: "≈ \(money(daily, currency: currency, privacy: privacy)) pro Tag")
    }

    static func spent(_ plan: SpendingPlan, currency: CurrencyCode, privacy: PrivacyPresentationState) -> String {
        plan.spent < 0
            ? String(localized: "\(money(-plan.spent, currency: currency, privacy: privacy)) mehr erstattet als ausgegeben")
            : String(localized: "\(money(plan.spent, currency: currency, privacy: privacy)) ausgegeben")
    }

    static func excluded(_ plan: SpendingPlan) -> String? {
        let codes = plan.forecast.foreignCurrenciesExcluded.map(\.rawValue)
        return codes.isEmpty ? nil : String(localized: "Ohne \(codes.joined(separator: ", "))")
    }

    static func barLabel(_ plan: SpendingPlan, currency: CurrencyCode, privacy: PrivacyPresentationState) -> String {
        guard !privacy.hidesAmounts else { return String(localized: "Beträge verborgen") }
        let spent = spent(plan, currency: currency, privacy: privacy)
        let open = money(plan.open, currency: currency, privacy: privacy)
        let rest = money(headline(plan), currency: currency, privacy: privacy)
        return plan.isOverAmount
            ? String(localized: "\(spent), \(open) offen, \(rest) drüber")
            : String(localized: "\(spent), \(open) offen, \(rest) frei")
    }
}

/// Ausgegeben, offen und frei als ein schmaler Balken; darunter Verbrauch
/// und der Betrag, der sich antippen und ändern lässt.
struct SpendingPlanUsage: View {
    let plan: SpendingPlan
    let currency: CurrencyCode
    let onEditAmount: () -> Void
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        if let amount = plan.amount {
            VStack(alignment: .leading, spacing: 0) {
                bar
                    .frame(height: 8)
                    .accessibilityElement()
                    .accessibilityLabel(SpendingPlanPresentation.barLabel(plan, currency: currency, privacy: privacyState))
                    .accessibilityIdentifier("plan-usage-bar")
                PlainAdaptiveRow {
                    Text(SpendingPlanPresentation.spent(plan, currency: currency, privacy: privacyState))
                        .foregroundStyle(.secondary)
                        // Der Balken liest den Wert bereits vor.
                        .accessibilityHidden(true)
                } trailing: {
                    let shown = SpendingPlanPresentation.money(amount, currency: currency, privacy: privacyState)
                    Button(action: onEditAmount) {
                        Text("von \(Text(shown).foregroundStyle(AppPalette.brand))")
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            #endif
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(privacyState.hidesAmounts
                        ? Text("Betrag ändern")
                        : Text("Betrag \(shown) ändern"))
                    .accessibilityIdentifier("plan-amount")
                }
                .monospacedDigit()
                #if os(macOS)
                .padding(.top, AppSpacing.xs)
                #endif
            }
        } else {
            Button(action: onEditAmount) {
                Text("Betrag festlegen")
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppPalette.brand)
            .accessibilityIdentifier("plan-amount")
        }
    }

    private var bar: some View {
        GeometryReader { proxy in
            // Verborgene Beträge verraten auch ihr Verhältnis nicht.
            let parts = privacyState.hidesAmounts ? [(Decimal(1), AppFill.track)] : [
                (max(0, plan.spent), AppPalette.spent),
                (plan.open, AppPalette.spent.opacity(0.4)),
                (max(0, plan.free ?? 0), AppFill.track)
            ].filter { $0.0 > 0 }
            let total = parts.reduce(Decimal(0)) { $0 + $1.0 }
            let gap: CGFloat = 2
            let width = max(0, proxy.size.width - gap * CGFloat(max(0, parts.count - 1)))
            HStack(spacing: gap) {
                ForEach(parts.indices, id: \.self) { index in
                    let share = NSDecimalNumber(decimal: parts[index].0 / total).doubleValue
                    RoundedRectangle(cornerRadius: 3)
                        .fill(parts[index].1)
                        .frame(width: width * share)
                }
            }
        }
    }
}

/// Eigenen Betrag für den Plan festlegen, ändern oder entfernen.
struct SpendingPlanAmountSheet: View {
    let model: DashboardModel
    @State private var text = ""
    @FocusState private var isFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    var body: some View {
        AdaptiveSheet(title: String(localized: "Betrag im Plan")) {
            Form {
                Section {
                    LabeledContent("Betrag") {
                        HStack(spacing: 4) {
                            TextField("Betrag", text: $text, prompt: Text(verbatim: DecimalInputField.display(0)))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                #if os(iOS)
                                .keyboardType(.decimalPad)
                                #endif
                                .focused($isFocused)
                                .onSubmit(save)
                                .accessibilityLabel("Betrag")
                                .accessibilityIdentifier("plan-amount-field")
                            Text(verbatim: DecimalInputField.currencySymbol(model.currency))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let actionError = model.actionError {
                        Label(actionError, systemImage: "exclamationmark.triangle")
                            .font(AppTypography.metadata)
                            .foregroundStyle(AppPalette.critical)
                            .accessibilityIdentifier("plan-amount-error")
                    } else {
                        DecimalInputEcho(text: text)
                    }
                } footer: {
                    Text("Gilt, bis du ihn änderst. Ohne eigenen Betrag zählt dein eingetragenes Gehalt.")
                }
                .untitledSection()
                if model.ownPlanAmount != nil {
                    Section {
                        Button("Betrag entfernen", role: .destructive) {
                            model.removeOwnPlanAmount()
                            dismiss()
                        }
                        .accessibilityIdentifier("plan-amount-remove")
                    }
                    .untitledSection()
                }
            }
            .financeFormStyle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Speichern", action: save)
                        .accessibilityIdentifier("plan-amount-save")
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #else
        .frame(width: 400, height: 300)
        #endif
        .onAppear {
            // Verborgene Beträge stehen auch nicht vorausgefüllt im Feld.
            if !privacyState.hidesAmounts, let amount = model.ownPlanAmount {
                text = DecimalInputField.editText(amount)
            }
            isFocused = true
        }
        .onChange(of: text) { model.dismissActionError() }
        .onDisappear { model.dismissActionError() }
    }

    private func save() {
        if model.saveOwnPlanAmount(text) { dismiss() }
    }
}
