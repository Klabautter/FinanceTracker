import Foundation

extension UUID {
    /// Kennung, die auf jedem Gerät und bei jedem Start aus demselben Text
    /// entsteht (FNV-1a). KEIN Hashable-Hash: der ist pro Prozess gesalzen.
    /// - Parameter prefix: acht Hex-Ziffern, je Art von Eintrag eigene.
    init(stableSeed seed: String, prefix: String) {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in seed.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        self.init(uuidString: prefix + String(format: "-0000-0000-0000-%012llX", hash & 0xFFFF_FFFF_FFFF))!
    }
}
