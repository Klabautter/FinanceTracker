import SwiftUI

struct PocketTransactionPicker: View {
    let model: PocketsModel

    @State private var searchText = ""
    @State private var accountID: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(PrivacyPresentationState.self) private var privacyState

    private struct CandidateScope: Hashable {
        let searchText: String
        let accountID: UUID?
    }

    private var isFiltered: Bool {
        accountID != nil || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        AdaptiveSheet(title: String(localized: "Transaktion hinzufügen")) {
            Group {
                switch model.candidatesScreenState {
                case .loading:
                    LoadingStateView(label: String(localized: "Lade verfügbare Transaktionen…"))
                case .failed(let message):
                    ErrorStateView(message: message) {
                        Task { await model.retryCandidates() }
                    }
                case .empty:
                    EmptyStateView(
                        title: isFiltered ? String(localized: "Keine Treffer") : String(localized: "Keine Transaktionen verfügbar"),
                        message: isFiltered
                            ? String(localized: "Ändere die Suche oder das Konto. Transaktionen, die schon in der Sammlung sind, stehen hier nicht.")
                            : String(localized: "Alle vorhandenen Transaktionen liegen bereits im automatischen Scope oder wurden hinzugefügt."),
                        systemImage: isFiltered ? "magnifyingglass" : "checkmark.circle"
                    )
                case .content:
                    List(model.candidateRows) { row in
                        HStack(spacing: AppSpacing.m) {
                            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                                Text(row.merchant).fontWeight(.medium)
                                Text("\(AppDateFormatter.day(row.date)) · \(row.account) · \(row.category)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(PrivacyAwareMoney.signed(row.transaction.amount, privacy: privacyState))
                                .monospacedDigit()
                                .accessibilityLabel(
                                    PrivacyAwareMoney.accessibilityLabel(
                                        row.transaction.amount,
                                        privacy: privacyState,
                                        signed: true
                                    )
                                )
                            Button("Hinzufügen") {
                                Task {
                                    await model.include(row.transaction)
                                    dismiss()
                                }
                            }
                            .disabled(model.isMutating)
                        }
                        .accessibilityElement(children: .contain)
                        #if os(iOS)
                        .listRowSeparator(.hidden)
                        #endif
                    }
                    #if os(iOS)
                    .financeFormStyle()
                    #endif
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let message = model.candidatesLoadState.failureMessage {
                            HStack(spacing: AppSpacing.m) {
                                InlineNotice(message: message, tone: .warning)
                                Button("Erneut laden") { Task { await model.retryCandidates() } }
                                    .accessibilityIdentifier("pocket-candidates-reload")
                            }
                            .padding(.horizontal, AppSpacing.l)
                            .padding(.vertical, AppSpacing.s)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Händler, Konto oder Kategorie")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fertig") { dismiss() }
                }
                ToolbarItem {
                    Menu {
                        Button("Alle Konten") { accountID = nil }
                        ForEach(model.accounts) { account in
                            Button(account.name) { accountID = account.id }
                        }
                    } label: {
                        Label(
                            accountID.flatMap { id in model.accounts.first { $0.id == id }?.name } ?? String(localized: "Alle Konten"),
                            systemImage: "line.3.horizontal.decrease.circle"
                        )
                    }
                    .accessibilityLabel("Nach Konto filtern")
                }
            }
            .task(id: CandidateScope(searchText: searchText, accountID: accountID)) {
                if !searchText.isEmpty {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                }
                await model.loadCandidates(searchText: searchText, accountID: accountID)
            }
        }
        #if os(macOS)
        .frame(width: 720, height: 560)
        #endif
    }
}
