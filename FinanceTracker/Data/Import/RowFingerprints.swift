import Foundation

/// Vergibt den Zeilen einer Datei ihre Fingerprints; die Bankantwort nutzt
/// dieselben Nummern (`BankRowAssignment`). Stimmen Tag, Betrag und Text mehrerer Zeilen
/// überein, zählt sie durch: Jede ist eine eigene Buchung und bekommt beim
/// nächsten Mal wieder dieselbe Nummer.
struct RowFingerprints {
    let source: TransactionSource
    let accountID: UUID
    private var usedNumbers: [String: Int] = [:]

    init(source: TransactionSource, accountID: UUID) {
        self.source = source
        self.accountID = accountID
    }

    /// - Parameter belongsToAnotherBooking: Unter diesem Fingerprint ist
    ///   nachweislich eine andere Buchung gespeichert. Die Zeile bekommt dann
    ///   die nächste Nummer, statt als deren Dublette zu gelten.
    mutating func next(
        for row: ImportedTransaction,
        belongsToAnotherBooking: (String) -> Bool
    ) -> String {
        let base = fingerprint(of: row, number: 1)
        var number = (usedNumbers[base] ?? 0) + 1
        var candidate = number == 1 ? base : fingerprint(of: row, number: number)
        while belongsToAnotherBooking(candidate) {
            number += 1
            candidate = fingerprint(of: row, number: number)
        }
        usedNumbers[base] = number
        return candidate
    }

    func fingerprint(of row: ImportedTransaction, number: Int) -> String {
        TransactionFingerprinter.fingerprint(
            source: source,
            accountID: accountID,
            bookingDate: row.bookedAt ?? row.authorizedAt,
            amount: row.amount,
            merchantOrDescription: row.rawMerchantName ?? row.rawDescription ?? "",
            balanceAfter: row.balanceAfter,
            occurrence: number
        )
    }
}
