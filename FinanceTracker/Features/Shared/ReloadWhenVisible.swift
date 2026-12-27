import SwiftUI

/// Lädt einen Bereich bei Datenänderungen nur neu, solange er sichtbar ist.
///
/// Besuchte Bereiche bleiben im Fenster eingehängt. Mit `.task(id:)` lud
/// jeder von ihnen bei JEDER Änderung (Import, Bankabruf, Kategorie) im
/// Hintergrund neu. Jetzt merkt sich ein unsichtbarer Bereich nur, dass er
/// veraltet ist, und lädt beim nächsten Anzeigen einmal. Ein neuer
/// Kalendertag zählt wie eine Änderung: Fälligkeiten, „heute“ und der
/// laufende Monat hängen daran.
private struct ReloadWhenVisible: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    let revision: Int
    let action: @MainActor () async -> Void
    @State private var today = Calendar.current.startOfDay(for: Date())
    @State private var loaded: Stand?

    private struct Stand: Equatable {
        let revision: Int
        let day: Date
    }

    func body(content: Content) -> some View {
        let current = Stand(revision: revision, day: today)
        content.task(id: isActive ? current : nil) {
            guard isActive, loaded != current else { return }
            await action()
            // Ein abgebrochenes Laden (neue Revision) zählt nicht als geladen.
            if !Task.isCancelled { loaded = current }
        }
        .onCalendarDayChange { today = $0 }
    }
}

/// Meldet den neuen Kalendertag. Beim Zurückkehren in die App zusätzlich
/// prüfen: Im Hintergrund oder Ruhezustand kommt die Meldung nicht immer an.
private struct CalendarDayChange: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let action: @MainActor (Date) -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
            ) { _ in action(Calendar.current.startOfDay(for: Date())) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { action(Calendar.current.startOfDay(for: Date())) }
            }
    }
}

extension View {
    /// Ruft `action` mit dem Tagesbeginn auf, wenn ein neuer Kalendertag
    /// begonnen haben kann. Auch am selben Tag: gleiche Werte ändern nichts.
    func onCalendarDayChange(perform action: @escaping @MainActor (Date) -> Void) -> some View {
        modifier(CalendarDayChange(action: action))
    }

    func reloadWhenVisible(revision: Int, perform action: @escaping @MainActor () async -> Void) -> some View {
        modifier(ReloadWhenVisible(revision: revision, action: action))
    }

    /// Pull-to-Refresh mit vorgeschaltetem stillem iCloud-Abgleich (sofern
    /// aktiviert). Ist iCloud-Sync ausgeschaltet, entsteht weder Fehler noch
    /// Verzögerung.
    ///
    /// - Parameters:
    ///   - includingBanks: Ruft vorher zusätzlich alle verbundenen Banken ab
    ///     (Übersicht, Konten und Transaktionen).
    ///   - isTable: siehe `pullToRefresh`.
    func syncRefreshable(includingBanks: Bool = false, isTable: Bool = false, _ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(SyncRefreshable(includingBanks: includingBanks, isTable: isTable, action: action))
    }
}

struct CloudRefreshAction: Sendable {
    private let run: @MainActor @Sendable () async -> Void

    init(_ run: @escaping @MainActor @Sendable () async -> Void = {}) {
        self.run = run
    }

    @MainActor
    func callAsFunction() async {
        await run()
    }
}

extension EnvironmentValues {
    /// Stiller iCloud-Abgleich für Pull-to-Refresh; Standard ist ein No-op
    /// (Tests, Previews oder deaktiviertes iCloud-Sync).
    @Entry var syncCloudBeforeRefresh = CloudRefreshAction()

    /// iCloud-Abgleich plus Abruf aller Banken für Pull-to-Refresh auf
    /// Übersicht und Konten; Standard ist ein No-op (Tests, Previews,
    /// `-ui-testing*`, Demo – dort ruft die App nie echte Banken ab).
    @Entry var syncBanksBeforeRefresh = CloudRefreshAction()
}

private struct SyncRefreshable: ViewModifier {
    @Environment(\.syncCloudBeforeRefresh) private var syncCloudBeforeRefresh
    @Environment(\.syncBanksBeforeRefresh) private var syncBanksBeforeRefresh
    let includingBanks: Bool
    let isTable: Bool
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content.pullToRefresh(isTable: isTable) {
            if includingBanks {
                await syncBanksBeforeRefresh()
            } else {
                await syncCloudBeforeRefresh()
            }
            // Neue Zahlen rollen (`HeroAmountText`) statt zu springen.
            await action()
        }
    }
}
