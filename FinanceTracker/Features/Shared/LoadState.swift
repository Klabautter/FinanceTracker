import Foundation

/// Ladezustand einer Ansicht als EIN Wert statt der Kombination aus
/// `isLoading`, `errorMessage` und „Liste leer“, aus der jede View ihre
/// eigene Regel baute (AGENTS #37).
///
/// Konvention: Ein Model hält `loadState` für das Laden seiner Daten und
/// getrennt davon `actionError` für Speichern/Löschen/Eingabefehler. Ein
/// Eingabefehler darf nie als „konnte nicht geladen werden“ erscheinen,
/// und ein Laden endet immer (`defer`), auch wenn es abgebrochen wird.
enum LoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)

    var isLoading: Bool { self == .loading }

    /// Meldung des letzten fehlgeschlagenen Ladens.
    var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }

    /// Zustand einer Seite, die aus mehreren Models lädt (z. B. der
    /// Plan-Tab): Fehler vor Laden vor geladen, dieselbe Rangfolge wie
    /// `ScreenState`. Welcher Abschnitt fehlschlug, zeigt die Seite selbst
    /// am Abschnitt; hier geht es nur um Spinner, Fehlerseite oder Inhalt.
    static func combined(_ states: [LoadState]) -> LoadState {
        if let message = states.lazy.compactMap(\.failureMessage).first { return .failed(message) }
        if states.contains(where: { $0 == .loading || $0 == .idle }) { return .loading }
        return .loaded
    }
}

/// Ein Laden zur Zeit: Ein Anstoß während des Ladens wird vorgemerkt und
/// danach nachgeholt. `loadOnce` liefert die Fehlermeldung oder `nil`.
@MainActor
final class CoalescedLoader {
    private var isRunning = false
    private var reloadRequested = false

    func run(
        _ loadOnce: @escaping @MainActor () async -> String?,
        setState: (LoadState) -> Void
    ) async {
        guard !isRunning else {
            reloadRequested = true
            return
        }
        isRunning = true
        setState(.loading)
        var failure: String?
        defer {
            isRunning = false
            setState(failure.map { .failed($0) } ?? .loaded)
        }
        reloadRequested = false
        failure = await loadOnce()
        while reloadRequested {
            reloadRequested = false
            // Eigener Task: Wer das erste Laden begonnen hat, kann schon
            // abgebrochen sein; der spätere Anstoß gilt trotzdem.
            failure = await Task { await loadOnce() }.value
        }
    }
}

/// Was der Screen zeigt, aus Ladezustand und Inhalt. Eine Regel für alle
/// Screens: Vorhandener Inhalt gewinnt immer (nie ein Spinner oder eine
/// Fehlerseite über Daten; Fehler und Nachladen erscheinen dann als
/// Hinweis), sonst Fehler vor Laden vor leer.
enum ScreenState: Equatable, Sendable {
    case loading
    case failed(String)
    case empty
    case content

    init(load: LoadState, hasContent: Bool) {
        if hasContent {
            self = .content
            return
        }
        switch load {
        case .failed(let message): self = .failed(message)
        case .loading, .idle: self = .loading
        case .loaded: self = .empty
        }
    }
}
