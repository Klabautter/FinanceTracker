import SwiftUI

/// Kurzweg aus dem Monatsverlauf. Die eigenständige Transaktionsliste
/// behält ihre Suche, Sortierung, Scrollposition und Auswahl.
struct DayBookingsSheet: View {
    let date: Date
    let model: DashboardModel
    let dependencies: AppDependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacy
    @State private var selectedTransaction: Transaction?

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                HStack {
                    SheetHeader(title: AppDateFormatter.day(date))
                    Button("Fertig") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, AppSpacing.xl)
                .padding(.vertical, AppSpacing.l)
                content
            }
            .frame(width: 520, height: 500)
            .background(AppPalette.canvas)
            .modifier(SharedUndoFocusedAction(undoService: dependencies.undoService))
            #else
            AdaptiveSheet(title: AppDateFormatter.day(date)) {
                content
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Fertig") { dismiss() }
                                .accessibilityIdentifier("home-day-done")
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            #endif
        }
        .sheet(item: $selectedTransaction) { transaction in
            TransactionDetailSheet(transactionID: transaction.id, dependencies: dependencies)
                #if os(macOS)
                .frame(width: 520, height: 620)
                #endif
        }
    }

    @ViewBuilder
    private var content: some View {
        let day = model.selectedDay.flatMap { $0.date == date ? $0 : nil }
        switch ScreenState(load: model.loadState, hasContent: (day?.bookings.count ?? 0) > 0) {
        case .loading:
            LoadingStateView()
        case .failed(let message):
            ErrorStateView(message: message) { Task { await model.load() } }
        case .empty:
            EmptyStateView(
                title: String(localized: "Keine Transaktionen"),
                message: String(localized: "Für diesen Tag liegen keine Transaktionen vor."),
                systemImage: "calendar"
            )
        case .content:
            if let day {
                List {
                    if let message = model.loadState.failureMessage {
                        InlineNotice(message: message, tone: .warning)
                        Button("Erneut laden") { Task { await model.load() } }
                    }
                    if !day.bookings.spending.isEmpty {
                        Section {
                            ForEach(day.bookings.spending) { transaction in
                                row(transaction, detail: .category, converted: day.bookings.converted[transaction.id])
                            }
                        } header: {
                            Text(day.spendingText(privacy: privacy))
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .monospacedDigit()
                        }
                    }
                    if !day.bookings.other.isEmpty {
                        Section("Nicht in den Ausgaben enthalten") {
                            ForEach(day.bookings.other) { transaction in
                                row(transaction, detail: .text(day.reasonForExclusion(transaction)))
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .textCase(nil)
                .scrollContentBackground(.hidden)
                .background(AppPalette.plainCanvas)
                #if os(macOS)
                .padding(.horizontal, AppSpacing.l)
                #endif
            }
        }
    }

    private func row(_ transaction: Transaction, detail: TransactionRowView.Detail, converted: Money? = nil) -> some View {
        Button { selectedTransaction = transaction } label: {
            TransactionRowView(
                transaction: transaction, category: model.category(for: transaction),
                detail: detail, showsDate: false, convertedAmount: converted
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("home-day-row-\(transaction.id)")
    }
}
