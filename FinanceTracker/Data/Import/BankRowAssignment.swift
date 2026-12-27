import Foundation

/// Ordnet den Umsätzen einer Bankantwort die gespeicherten Buchungen zu,
/// jeder höchstens eine und jede höchstens einmal.
///
/// Die Zuordnung hängt nicht an der Reihenfolge der Antwort: Sichere Paare
/// kommen zuerst, für alle Zeilen, danach die nächstunsichereren. Einzeln
/// von oben nach unten abgearbeitet, nahm sonst ein neuer Kauf einer noch
/// offenen, gleich teuren Vormerkung die Zeile weg, und einer von beiden
/// fehlte.
struct BankRowAssignment {
    enum Target {
        case new
        /// - Parameter hasSameID: über die Kennung der Bank gefunden, nicht
        ///   nur über Tag, Betrag und Text.
        case stored(Transaction, hasSameID: Bool)
        /// Dieselbe Kennung steht in der Antwort schon in einer anderen Zeile.
        case repeated
    }

    private(set) var targets: [Target]
    private(set) var fingerprints: [String]
    /// Gespeicherte Buchungen, die in der Antwort vorkommen.
    private(set) var claimedIDs = Set<UUID>()

    /// - Parameters:
    ///   - drafts: die Umsätze der Antwort, Händler schon bereinigt.
    ///   - stored: Buchungen derselben Quelle auf demselben Konto.
    ///   - revivesCancelled: Stornierte Vormerkungen können doch noch
    ///     gebucht werden (`PendingBookedReconciler`).
    init(
        rows: [ImportedTransaction],
        drafts: [Transaction],
        stored: [Transaction],
        source: TransactionSource,
        accountID: UUID,
        revivesCancelled: Bool
    ) {
        let numbering = RowFingerprints(source: source, accountID: accountID)
        let bases = rows.map { numbering.fingerprint(of: $0, number: 1) }
        let groupSizes = bases.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let storedByFingerprint = Dictionary(
            stored.compactMap { row in row.sourceFingerprint.map { ($0, row) } }, uniquingKeysWith: { first, _ in first }
        )
        let storedByID = Dictionary(
            stored.compactMap { row in row.externalID.map { (IDKey(id: $0, currency: row.amount.currency), row) } },
            uniquingKeysWith: { first, _ in first }
        )
        var claimed = Set<UUID>()
        var found: [Target?] = Array(repeating: nil, count: rows.count)
        var foundFingerprints: [String?] = Array(repeating: nil, count: rows.count)

        /// Gespeicherte Buchungen mit demselben Tag, Betrag und Text. Ihre
        /// Nummern haben Lücken: Wird die erste von zweien an einem anderen
        /// Tag gebucht, trägt die übrige weiter die Zwei.
        func lookalikes(of index: Int) -> [(fingerprint: String, row: Transaction)] {
            var result: [(String, Transaction)] = []
            var last = groupSizes[bases[index], default: 1] + Self.toleratedGap
            var number = 1
            while number <= last {
                let fingerprint = number == 1 ? bases[index] : numbering.fingerprint(of: rows[index], number: number)
                if let row = storedByFingerprint[fingerprint] {
                    result.append((fingerprint, row))
                    last = max(last, number + Self.toleratedGap)
                }
                number += 1
            }
            return result
        }
        func claimLookalike(_ index: Int, where accepts: (Transaction) -> Bool) {
            guard found[index] == nil,
                  let match = lookalikes(of: index).first(where: { !claimed.contains($0.row.id) && accepts($0.row) }) else { return }
            claimed.insert(match.row.id)
            found[index] = .stored(match.row, hasSameID: false)
            foundFingerprints[index] = match.fingerprint
        }

        let booked = rows.indices.filter { rows[$0].status != .pending }
        let pending = rows.indices.filter { rows[$0].status == .pending }

        // 1) Dieselbe Kennung. Gebuchte zuerst: Führt die Antwort einen Umsatz
        //    vorgemerkt und gebucht, gilt die Buchung.
        var seenIDs = Set<IDKey>()
        for index in booked + pending {
            guard let id = rows[index].externalID else { continue }
            let key = IDKey(id: id, currency: rows[index].amount.currency)
            if !seenIDs.insert(key).inserted {
                found[index] = .repeated
            } else if let row = storedByID[key], claimed.insert(row.id).inserted {
                found[index] = .stored(row, hasSameID: true)
            }
        }

        // 2) Gleicher Tag, Betrag und Text im selben Zustand. Nennt die
        //    Antwort die alte Kennung nicht mehr, hat die Bank sie gewechselt.
        for index in booked { claimLookalike(index) { $0.status == .booked } }
        for index in pending { claimLookalike(index) { $0.status == .pending } }

        // 3) Eine Vormerkung, die nicht mehr als solche gemeldet wird, wurde
        //    gebucht: am selben Tag, sonst die nächstliegende.
        for index in booked { claimLookalike(index) { $0.status == .pending } }
        let reconciler = PendingBookedReconciler()
        var open = stored.filter {
            !claimed.contains($0.id) && ($0.status == .pending || (revivesCancelled && $0.status == .cancelled))
        }
        for index in booked where found[index] == nil {
            guard let row = reconciler.findTarget(for: drafts[index], among: open, includingCancelled: revivesCancelled) else { continue }
            open.removeAll { $0.id == row.id }
            claimed.insert(row.id)
            found[index] = .stored(row, hasSameID: false)
        }

        // 4) Was sonst noch gleich aussieht (stornierte, die wieder da sind).
        for index in booked + pending { claimLookalike(index) { _ in true } }

        // Jede übrige Zeile bekommt eine Nummer, die noch niemand trägt.
        var used = Set(foundFingerprints.compactMap { $0 })
        for index in rows.indices where foundFingerprints[index] == nil {
            if case .stored(let row, _) = found[index], let own = row.sourceFingerprint,
               lookalikes(of: index).contains(where: { $0.fingerprint == own }), used.insert(own).inserted {
                foundFingerprints[index] = own
                continue
            }
            var number = 1
            var fingerprint = bases[index]
            while storedByFingerprint[fingerprint] != nil || used.contains(fingerprint) {
                number += 1
                fingerprint = numbering.fingerprint(of: rows[index], number: number)
            }
            used.insert(fingerprint)
            foundFingerprints[index] = fingerprint
        }

        targets = found.map { $0 ?? .new }
        fingerprints = zip(foundFingerprints, bases).map { $0 ?? $1 }
        claimedIDs = claimed
    }

    private static let toleratedGap = 5

    private struct IDKey: Hashable {
        let id: String
        let currency: CurrencyCode
    }
}
