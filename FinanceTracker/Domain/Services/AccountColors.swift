import Foundation

/// Feste Farbe je Konto, allein aus den Konto-IDs berechnet: unabhängig von
/// Guthaben, Sortierung und Gerät. `accountIDs` müssen alle Konten sein,
/// auch ausgeblendete und getrennte, sonst weichen die Farben ab.
///
/// Jedes Konto wünscht sich über einen stabilen Hash eine Farbe. Wünschen
/// sich zwei dieselbe, behält sie die kleinere ID; die übrigen nehmen in
/// ID-Reihenfolge die nächste freie. Erst ab dem neunten Konto wiederholen
/// sich Farben.
struct AccountColors: Sendable, Equatable {
    static let palette: [CategoryColorToken] = [.blue, .green, .orange, .purple, .teal, .indigo, .yellow, .red]

    private let tokens: [UUID: CategoryColorToken]

    init(accountIDs: some Sequence<UUID> = []) {
        let ordered = Set(accountIDs).sorted { $0.uuidString < $1.uuidString }
        var tokens: [UUID: CategoryColorToken] = [:]
        var free = Set(Self.palette.indices)
        var displaced: [(id: UUID, wish: Int)] = []
        for id in ordered {
            let wish = Self.preferredIndex(for: id)
            if free.remove(wish) != nil {
                tokens[id] = Self.palette[wish]
            } else {
                displaced.append((id, wish))
            }
        }
        for (id, wish) in displaced {
            let index = (0..<Self.palette.count)
                .map { (wish + $0) % Self.palette.count }
                .first { free.contains($0) } ?? wish
            free.remove(index)
            tokens[id] = Self.palette[index]
        }
        self.tokens = tokens
    }

    init(_ accounts: [Account]) {
        self.init(accountIDs: accounts.map(\.id))
    }

    /// Grau für ein unbekanntes Konto.
    subscript(id: UUID) -> CategoryColorToken { tokens[id] ?? .gray }

    /// FNV-1a. Swifts `Hasher` ist je Programmstart anders.
    static func preferredIndex(for id: UUID) -> Int {
        let hash = withUnsafeBytes(of: id.uuid) { bytes in
            bytes.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        }
        return Int(hash % UInt64(palette.count))
    }
}
