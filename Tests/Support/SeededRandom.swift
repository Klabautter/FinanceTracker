import Foundation

/// Zufall mit festem Startwert (SplitMix64): Derselbe Startwert ergibt immer
/// dieselbe Abfolge, ein Fehler lässt sich damit beliebig oft nachstellen.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0 ..< 100, using: &self) < percent }

    /// Eine Kennung aus dem Startwert: `UUID()` änderte bei jedem Lauf die
    /// Reihenfolge, in der Datensätze verarbeitet werden.
    mutating func uuid() -> UUID {
        let bytes = [next(), next()].flatMap { value in (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
