#if os(iOS)
import SwiftUI

/// Monat des geplanten Termins, gruppiert nach tatsächlichem Buchungstag.
struct PlanSettledSheet: View {
    let model: FixkostenModel
    let dependencies: AppDependencies
    @Environment(\.dismiss) private var dismiss
    @State private var selected: PlanRecurringPresentation.SettledItem?

    var body: some View {
        let days = PlanRecurringPresentation(model: model).settledDays
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(days) { day in
                        Text(AppDateFormatter.relativeShortDay(day.date))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.top, AppSpacing.m)
                            .padding(.bottom, AppSpacing.xs)
                        ForEach(day.items) { item in
                            settledRow(item)
                        }
                    }
                }
                .padding(.horizontal, AppLayout.pageHorizontalPadding)
                .padding(.bottom)
            }
            .overlay {
                if days.isEmpty { Text("Keine erledigten Zahlungen").foregroundStyle(.secondary) }
            }
            .background(AppPalette.plainCanvas)
            .navigationTitle("Erledigt im \(Date.now.formatted(.dateTime.month(.wide)))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }.accessibilityIdentifier("plan-settled-done")
                }
            }
            .sheet(item: $selected) { item in
                TransactionDetailSheet(transactionID: item.transaction.id, dependencies: dependencies)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func settledRow(_ item: PlanRecurringPresentation.SettledItem) -> some View {
        Button {
            selected = item
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: AppSpacing.s) {
                InitialMark(
                    name: item.commitment.name,
                    color: model.category(for: item.commitment)?.colorToken.pastel
                        ?? (item.commitment.direction == .income ? CategoryColorToken.green.pastel : nil)
                )
                PlainAdaptiveRow {
                    Text(item.commitment.name).font(.callout.weight(.medium))
                        .multilineTextAlignment(.leading)
                } trailing: {
                    MoneyText(money: item.transaction.amount, signed: true).font(.callout.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Öffnet die zugehörige Buchung.")
        .accessibilityIdentifier("plan-settled-row-\(item.transaction.id.uuidString)")
    }
}
#endif
