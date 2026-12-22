import SwiftUI

struct EmptyStateView<Actions: View>: View {
    let title: String
    let message: String
    let systemImage: String
    var tint: Color = AppPalette.brand
    var titleIdentifier = ""
    private let actions: Actions

    init(
        title: String,
        message: String,
        systemImage: String,
        tint: Color = AppPalette.brand,
        titleIdentifier: String = "",
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
        self.titleIdentifier = titleIdentifier
        self.actions = actions()
    }

    var body: some View {
        #if os(iOS)
        calmBody
        #else
        centeredBody
        #endif
    }

    #if os(iOS)
    /// iPhone: wie die leeren Abschnitte im Plan-Tab – fetter Titel, ein
    /// erklärender Satz, darunter die Aktion; linksbündig oben auf der
    /// Seite, ohne Symbolkachel.
    private var calmBody: some View {
        VStack(alignment: .leading, spacing: AppSpacing.s) {
            Text(title)
                .font(AppTypography.groupTitle)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(titleIdentifier)
            if !message.isEmpty {
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if Actions.self != EmptyView.self {
                VStack(alignment: .leading, spacing: AppSpacing.s) {
                    actions
                }
                .padding(.top, AppSpacing.s)
            }
        }
        .padding(.horizontal, AppLayout.pageHorizontalPadding)
        .padding(.top, AppSpacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
    }
    #endif

    private var centeredBody: some View {
        VStack(spacing: AppSpacing.m) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.08))
                    .frame(width: 88, height: 88)
                IconTile(systemName: systemImage, color: tint, size: 52)
            }
            .accessibilityHidden(true)
            Text(title)
                .font(.system(.title3).weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(titleIdentifier)
            if !message.isEmpty {
                Text(message)
                    .font(AppTypography.supporting)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if Actions.self != EmptyView.self {
                VStack(spacing: AppSpacing.s) {
                    actions
                }
                .controlSize(.large)
                .padding(.top, AppSpacing.s)
            }
        }
        .padding(AppSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyStateView where Actions == EmptyView {
    init(title: String, message: String, systemImage: String, tint: Color = AppPalette.brand, titleIdentifier: String = "") {
        self.init(title: title, message: message, systemImage: systemImage, tint: tint, titleIdentifier: titleIdentifier) { EmptyView() }
    }
}

/// Trennt eine Fehlermeldung in Überschrift und Erklärung: Der erste Satz
/// sagt, was nicht ging, der Rest steht darunter. Eine Meldung ohne kurzen
/// ersten Satz bekommt die allgemeine Überschrift.
struct ErrorStateText: Equatable {
    let title: String
    let detail: String?

    init(message: String, fallbackTitle: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var sentenceEnd: String.Index?
        // Ein Satz endet vor einem Großbuchstaben. Mindestens drei Zeichen
        // vor dem Punkt schließen „z. B.“ und „d. h.“ aus.
        for match in text.matches(of: /[^\s.]{3,}([.!?])\s+(?=[\p{Lu}„])/) {
            sentenceEnd = match.output.1.startIndex
            break
        }
        let first = sentenceEnd.map { String(text[..<$0]) }
            ?? (text.hasSuffix(".") ? String(text.dropLast()) : text)
        guard !first.isEmpty, first.count <= Self.longestTitle, !first.contains(where: \.isNewline) else {
            title = fallbackTitle
            detail = text.isEmpty ? nil : text
            return
        }
        title = first
        let rest = sentenceEnd.map { text[text.index(after: $0)...].trimmingCharacters(in: .whitespaces) } ?? ""
        detail = rest.isEmpty ? nil : rest
    }

    private static let longestTitle = 80
}

/// Fehlerseite. Dieselbe Form wie der Leerzustand; die Überschrift sagt
/// direkt, was nicht ging.
struct ErrorStateView: View {
    let message: String
    var fallbackTitle = String(localized: "Das hat nicht geklappt")
    var retryAction: (() -> Void)?

    var body: some View {
        let text = ErrorStateText(message: message, fallbackTitle: fallbackTitle)
        EmptyStateView(
            title: text.title,
            message: text.detail ?? "",
            systemImage: "exclamationmark.triangle.fill",
            tint: AppPalette.critical
        ) {
            if let retryAction {
                Button("Erneut versuchen", action: retryAction)
                    .primaryActionStyle()
            }
        }
    }
}

struct LoadingStateView: View {
    var label: String = String(localized: "Lade Daten …")
    /// Kurze Ladevorgänge zeigen keinen Spinner: er erscheint erst nach
    /// dieser Zeit, sonst flackert jeder Bereichswechsel.
    var delay: Duration = LoadingStateView.defaultDelay

    static let defaultDelay: Duration = .milliseconds(200)

    @State private var isVisible = false

    var body: some View {
        VStack(spacing: AppSpacing.m) {
            ProgressView()
                .controlSize(.regular)
            Text(label)
                .font(AppTypography.supporting)
                .foregroundStyle(.secondary)
        }
        .opacity(isVisible ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .task {
            guard !isVisible else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            isVisible = true
        }
    }
}

/// Reine Darstellungslogik des Kursstatus (ohne SwiftUI testbar).
/// Eine Zeile, neutral solange der Kurs frisch ist. Warnung nur, wenn der
/// Kurs als veraltet markiert ist oder das Kursdatum älter als `warningAge`
/// ist; ein fehlgeschlagener Refresh bei frischem Cache ist kein Alarm.
enum FXRateStatusPresentation {
    /// Ab diesem Alter des Kursdatums gilt der Kurs als veraltet.
    static let warningAge: TimeInterval = 30 * 24 * 60 * 60

    static var explanation: String {
        String(localized: "Transaktionen in Fremdwährung zählen zum EZB-Kurs ihres Buchungstags, Kontostände zum aktuellen Kurs.")
    }

    static func quoteDate(for snapshot: FXRateSnapshot) -> Date? {
        if let date = snapshot.quoteDate { return date }
        if snapshot.source == .fallback { return CurrencyConverter.referenceEURQuoteDate }
        return nil
    }

    static func isWarning(_ snapshot: FXRateSnapshot, now: Date = Date()) -> Bool {
        if snapshot.isStale { return true }
        guard let date = quoteDate(for: snapshot) else { return true }
        return now.timeIntervalSince(date) > warningAge
    }

    /// Kompakt: „EZB-Referenzkurs · Stand 1. Okt. 2026"; bei Warnung mit
    /// Präfix „Kurs veraltet" und ggf. „Aktualisierung fehlgeschlagen".
    /// `detailed` (Einstellungen) nennt Abrufdatum und Refresh-Fehler immer.
    static func text(for snapshot: FXRateSnapshot, now: Date = Date(), detailed: Bool = false) -> String {
        let dateText = quoteDate(for: snapshot).map { AppDateFormatter.day($0) } ?? String(localized: "unbekannt")
        let sourceText = switch snapshot.source {
        case .live: String(localized: "EZB-Referenzkurs")
        case .cache: String(localized: "EZB-Referenzkurs aus Cache")
        case .fallback: String(localized: "Statischer Richtkurs")
        }
        let warning = isWarning(snapshot, now: now)
        var parts: [String] = []
        if warning { parts.append(String(localized: "Kurs veraltet")) }
        parts.append(String(localized: "\(sourceText) · Stand \(dateText)"))
        if detailed, let fetched = snapshot.fetchedAt {
            parts.append(String(localized: "abgerufen \(AppDateFormatter.day(fetched))"))
        }
        if snapshot.refreshFailed, warning || detailed {
            parts.append(String(localized: "Aktualisierung fehlgeschlagen"))
        }
        return parts.joined(separator: " · ")
    }

    static func systemImage(for snapshot: FXRateSnapshot, now: Date = Date()) -> String {
        isWarning(snapshot, now: now) ? "exclamationmark.triangle" : "arrow.left.arrow.right.circle"
    }
}

/// Kompakte FX-Statuszeile (EZB-Kurse, #19/#35): eine Zeile, Erklärung als
/// Tooltip. Reine Präsentation: Kurse kommen als `FXRateSnapshot` herein.
/// Verhalten: lädt (`isLoading`, noch kein Snapshot) → Ladezeile;
/// Snapshot → Quelle + Stand; `nil` ohne Laden → keine Fremdwährung im
/// Scope, die Zeile blendet sich aus. `detailed` (Einstellungen) zeigt die
/// Erklärung zusätzlich als Text.
struct FXRateStatusView: View {
    let snapshot: FXRateSnapshot?
    let isLoading: Bool
    var detailed: Bool = false

    var body: some View {
        Group {
            if isLoading, snapshot == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Kurse werden geladen …")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Wechselkurse werden geladen")
            } else if let snapshot {
                let warning = FXRateStatusPresentation.isWarning(snapshot)
                let text = FXRateStatusPresentation.text(for: snapshot, detailed: detailed)
                VStack(alignment: .leading, spacing: 3) {
                    Label(text, systemImage: FXRateStatusPresentation.systemImage(for: snapshot))
                        .font(AppTypography.metadata.weight(warning ? .medium : .regular))
                        .foregroundStyle(warning ? AppPalette.warning : Color.secondary)
                        .accessibilityLabel("Wechselkurs-Status: \(text)")
                        .help(FXRateStatusPresentation.explanation)
                    if detailed {
                        Text(FXRateStatusPresentation.explanation)
                            .font(AppTypography.compactMetadata)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .accessibilityIdentifier("fx-rate-status")
    }
}

/// Gemeinsamer, kompakter Hinweis zu umgerechneten/ausgeschlossenen
/// Fremdwährungen inklusive Kursstatus.
struct CurrencyConversionNotice: View {
    let snapshot: AnalyticsSnapshot
    let baseCurrency: CurrencyCode
    let fxSnapshot: FXRateSnapshot?
    let fxIsLoading: Bool

    /// Nur wenn etwas fehlt oder der Kurs veraltet ist, braucht es den
    /// auffälligen Kasten; eine gewöhnliche Umrechnung ist eine leise Zeile
    /// mit den Details als Tooltip.
    var needsAttention: Bool {
        snapshot.excludedForeignTransactionCount > 0
            || (fxSnapshot.map { FXRateStatusPresentation.isWarning($0) } ?? false)
    }

    private var convertedText: String {
        let count = snapshot.convertedForeignTransactionCount
        let currencies = snapshot.convertedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
        return count == 1
            ? String(localized: "1 Transaktion in \(currencies) wurde zum Referenzkurs in \(baseCurrency.rawValue) umgerechnet.")
            : String(localized: "\(count) Transaktionen in \(currencies) wurden zum Referenzkurs in \(baseCurrency.rawValue) umgerechnet.")
    }

    /// Nur gewöhnlich Umgerechnetes: „USD“ oder „CHF, USD“; sonst `nil`.
    var ordinaryConversion: String? {
        guard !needsAttention, snapshot.convertedForeignTransactionCount > 0 else { return nil }
        return snapshot.convertedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
    }

    /// Anzahl, Währungen und Kursstand der gewöhnlichen Umrechnung.
    var explanation: [String] {
        [convertedText, fxSnapshot.map { FXRateStatusPresentation.text(for: $0, detailed: false) }].compactMap { $0 }
    }

    var body: some View {
        if let currencies = ordinaryConversion {
            Label(String(localized: "Enthält umgerechnete Beträge in \(currencies)"), systemImage: "arrow.left.arrow.right.circle")
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(explanation.joined(separator: "\n"))
                .accessibilityLabel(explanation.joined(separator: " "))
        } else if snapshot.convertedForeignTransactionCount > 0 || snapshot.excludedForeignTransactionCount > 0 {
            VStack(alignment: .leading, spacing: 6) {
                if snapshot.excludedForeignTransactionCount > 0 {
                    let count = snapshot.excludedForeignTransactionCount
                    let currencies = snapshot.excludedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
                    Label(
                        count == 1
                            ? String(localized: "1 Transaktion in \(currencies) ist nicht in den Summen enthalten (kein Referenzkurs).")
                            : String(localized: "\(count) Transaktionen in \(currencies) sind nicht in den Summen enthalten (kein Referenzkurs)."),
                        systemImage: "info.circle"
                    )
                    .font(AppTypography.metadata)
                    .foregroundStyle(AppPalette.warning)
                }
                if snapshot.convertedForeignTransactionCount > 0 {
                    let count = snapshot.convertedForeignTransactionCount
                    let currencies = snapshot.convertedCurrencies.map(\.rawValue).sorted().joined(separator: ", ")
                    Label(
                        count == 1
                            ? String(localized: "1 Transaktion in \(currencies) wurde zum Referenzkurs in \(baseCurrency.rawValue) umgerechnet.")
                            : String(localized: "\(count) Transaktionen in \(currencies) wurden zum Referenzkurs in \(baseCurrency.rawValue) umgerechnet."),
                        systemImage: "arrow.left.arrow.right.circle"
                    )
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                }
                FXRateStatusView(snapshot: fxSnapshot, isLoading: fxIsLoading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .fill(AppPalette.sunken)
            )
        }
    }
}
