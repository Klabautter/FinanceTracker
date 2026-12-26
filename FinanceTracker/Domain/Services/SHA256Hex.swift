import CryptoKit
import Foundation

extension SHA256 {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// Prüfsumme als Hex-Text. Fingerprints und Sync-Prüfsummen sind so
    /// gespeichert, die Schreibweise darf sich nie ändern. Ohne
    /// `String(format:)` je Byte, das kostet beim Import spürbar Zeit.
    static func hexString(of data: Data) -> String {
        String(decoding: hash(data: data).flatMap { [hexDigits[Int($0 >> 4)], hexDigits[Int($0 & 0x0f)]] }, as: UTF8.self)
    }
}
