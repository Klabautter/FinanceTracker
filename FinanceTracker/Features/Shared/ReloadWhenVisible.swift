import SwiftUI

/// Lädt einen Bereich bei Datenänderungen nur neu, solange er sichtbar ist.
///
/// Besuchte Bereiche bleiben im Fenster eingehängt. Mit `.task(id:)` lud
/// jeder von ihnen bei JEDER Änderung (Import, Bankabruf, Kategorie) im
/// Hintergrund neu. Jetzt merkt sich ein unsichtbarer Bereich nur, dass er
/// veraltet ist, und lädt beim nächsten Anzeigen einmal.
private struct ReloadWhenVisible: ViewModifier {
    @Environment(\.isWorkspaceActive) private var isActive
    let revision: Int
    let action: @MainActor () async -> Void
    @State private var loadedRevision: Int?

    func body(content: Content) -> some View {
        content.task(id: isActive ? revision : nil) {
            guard isActive, loadedRevision != revision else { return }
            await action()
            // Ein abgebrochenes Laden (neue Revision) zählt nicht als geladen.
            if !Task.isCancelled { loadedRevision = revision }
        }
    }
}

extension View {
    func reloadWhenVisible(revision: Int, perform action: @escaping @MainActor () async -> Void) -> some View {
        modifier(ReloadWhenVisible(revision: revision, action: action))
    }

    /// Pull-to-Refresh mit vorgeschaltetem stillem iCloud-Abgleich (sofern
    /// aktiviert). Ist iCloud-Sync ausgeschaltet, entsteht weder Fehler noch
    /// Verzögerung.
    ///
    /// - Parameter includingBanks: Ruft vorher zusätzlich alle verbundenen
    ///   Banken ab (Übersicht und Konten: „Kontostand neu laden“).
    func syncRefreshable(includingBanks: Bool = false, _ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(SyncRefreshable(includingBanks: includingBanks, action: action))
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
    let action: @MainActor () async -> Void
    /// Zählt abgeschlossene Aktualisierungen für das haptische Feedback.
    @State private var finishedRefreshes = 0

    func body(content: Content) -> some View {
        content
            .refreshable {
                // Auch ein abgebrochenes Laden meldet sich zurück.
                defer { finishedRefreshes += 1 }
                if includingBanks {
                    await syncBanksBeforeRefresh()
                } else {
                    await syncCloudBeforeRefresh()
                }
                // Neue Zahlen rollen (`HeroAmountText`) statt zu springen.
                await action()
            }
            .sensoryFeedback(.impact(weight: .light), trigger: finishedRefreshes)
    }
}
