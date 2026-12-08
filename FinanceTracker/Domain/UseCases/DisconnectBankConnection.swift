import Foundation

/// Trennt genau eine Bankverbindung. Ihre Konten bleiben mit allen Buchungen
/// erhalten, werden aber nicht mehr abgerufen („Getrennte Konten"). Andere
/// Verbindungen und die Zugangsdaten des Anbieters bleiben unberührt.
///
/// Atomar: Konten lösen und Verbindung löschen geschieht in einem
/// Schreibvorgang des Repositories. Scheitert er, bleibt alles wie vorher,
/// statt halb gelöste Konten oder eine kontolose Verbindung zu hinterlassen.
struct DisconnectBankConnection: Sendable {
    let connectionRepository: any ConnectionRepository

    func callAsFunction(_ connection: Connection) async throws {
        try await connectionRepository.disconnect(id: connection.id)
    }
}
