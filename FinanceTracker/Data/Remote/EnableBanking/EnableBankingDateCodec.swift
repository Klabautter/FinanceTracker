import Foundation

enum EnableBankingDateCodec {
    private static let dayFormat = "yyyy-MM-dd"

    static func parse(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }

        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = dayFormat
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = TimeZone(identifier: "UTC")
        dayFormatter.isLenient = false
        if let date = dayFormatter.date(from: trimmed), dayFormatter.string(from: date) == trimmed {
            return date
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoWithFractional.date(from: trimmed) {
            return date
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: trimmed)
    }
}
