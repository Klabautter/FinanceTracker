import SwiftUI

struct WalletCaptureView: View {
    @State private var model: WalletCaptureModel
    @State private var confirmsClear = false
    @Environment(PrivacyPresentationState.self) private var privacyState
    @Environment(\.scenePhase) private var scenePhase

    init(dependencies: WalletCaptureModel.Dependencies) {
        _model = State(initialValue: WalletCaptureModel(dependencies: dependencies))
    }

    var body: some View {
        Group {
            switch ScreenState(load: model.loadState, hasContent: model.hasContent) {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Protokoll nicht lesbar", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Erneut versuchen") { Task { await model.load() } }
                    Button("Zurücksetzen", role: .destructive) { confirmsClear = true }
                }
            case .empty:
                ContentUnavailableView {
                    Label("Noch nichts angekommen", systemImage: "wave.3.right")
                } description: {
                    Text("Hier steht jede Zahlung, die dein Kurzbefehl übergibt. Bleibt es nach einer Zahlung leer, hat er FinanceTracker nicht erreicht.")
                }
            case .content:
                content
            }
        }
        .workspaceNavigationTitle(String(localized: "Apple Pay"))
        .workspaceCanvas()
        .task { await model.load() }
        .onChange(of: scenePhase) { _, phase in
            // Nach dem Bezahlen zurück in die App: neuer Eintrag sofort da.
            if phase == .active { Task { await model.load() } }
        }
        .deletionDialog(
            "Protokoll leeren?",
            message: Text("Transaktionen und Kartenzuordnung bleiben. Zahlungen, die noch auf ein Konto warten, gehen verloren."),
            destructiveTitle: "Leeren",
            isPresented: $confirmsClear
        ) {
            Task { await model.clearEntries() }
        }
    }

    private var content: some View {
        Form {
            if let message = model.loadState.failureMessage ?? model.actionError {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(AppTypography.sectionSubtitle)
                    .foregroundStyle(AppPalette.critical)
            }
            if !model.cards.isEmpty {
                Section("Karten") {
                    ForEach(model.cards) { card in
                        Picker(card.title, selection: Binding(
                            get: { card.accountID },
                            set: { accountID in Task { await model.assign(card, to: accountID) } }
                        )) {
                            Text("Konto wählen").tag(UUID?.none)
                            ForEach(model.accounts) { account in
                                ColorMenuLabel(title: account.name, token: model.accountColors[account.id]).tag(UUID?.some(account.id))
                            }
                        }
                        .disabled(model.isAssigning)
                        .accessibilityLabel("Konto für \(card.title)")
                    }
                }
            }
            Section("Protokoll") {
                if model.entries.isEmpty {
                    Text("Noch nichts angekommen").foregroundStyle(.secondary)
                }
                ForEach(model.entries) { entry in
                    row(entry)
                }
                if !model.entries.isEmpty {
                    Button("Protokoll leeren …", role: .destructive) { confirmsClear = true }
                        .foregroundStyle(AppPalette.critical)
                        .accessibilityIdentifier("wallet-capture-clear")
                }
            }
        }
        .financeFormStyle()
        .refreshable { await model.load() }
    }

    private func row(_ entry: WalletCaptureEntry) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.merchant ?? entry.cardTitle ?? String(localized: "Ohne Händler"))
                    .lineLimit(1)
                Spacer(minLength: AppSpacing.s)
                Text(entry.receivedText.map(privacyState.masked) ?? "–")
                    .monospacedDigit()
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
            Text(entry.statusText)
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(entry.needsAttention ? AppPalette.warning : .secondary)
            Text([entry.receivedAt.formatted(date: .abbreviated, time: .standard), entry.cardTitle]
                .compactMap(\.self).joined(separator: " · "))
                .font(AppTypography.sectionSubtitle)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview("Apple Pay") {
    NavigationStack {
        WalletCaptureView(dependencies: PreviewDependencies.dependencies())
    }
    .environment(PrivacyPresentationState())
}
#endif
