import Foundation

/// Zählt Datenänderungen, damit Ansichten nachladen. Lesen und Erhöhen nur
/// auf dem MainActor; dadurch ist der Tracker ohne `@unchecked` `Sendable`.
@MainActor
@Observable
final class DataChangeTracker {
    private(set) var revision = 0
    /// Zählt nur Änderungen dieses Geräts. Von iCloud eingespielte Daten
    /// zählen nicht, sonst löste jeder Abgleich den nächsten aus.
    private(set) var localRevision = 0

    /// Darf überall erzeugt werden (die Abhängigkeiten entstehen beim Start
    /// abseits des MainActors); es wird nur der Startwert gesetzt.
    nonisolated init() {}

    func markChanged() {
        revision += 1
        localRevision += 1
    }

    /// Daten eines anderen Geräts wurden eingespielt.
    func markChangedByCloudSync() {
        revision += 1
    }

    /// Meldet eine Änderung, die eine Ansicht selbst schon zeigt. Deren
    /// geladener Stand rückt nur mit, wenn er vorher aktuell war; sonst
    /// ginge eine fremde Änderung verloren, die noch nicht geladen ist.
    func markChanged(shownBy loadedRevision: inout Int?) {
        let wasCurrent = loadedRevision == revision
        markChanged()
        if wasCurrent { loadedRevision = revision }
    }
}
