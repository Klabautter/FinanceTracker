import Foundation

/// Aus wessen Sicht eine Datei ihre Beträge schreibt. Wird einmal für die
/// ganze Datei bestimmt und beim Lesen des Betrags angewendet; danach gilt
/// überall die Sicht des Kontos (Abgang negativ, #16).
enum AmountConvention: String, Sendable {
    /// Kontoauszug: Abgänge negativ, Zugänge positiv.
    case account
    /// Kartenabrechnung: Käufe positiv, Zahlungen an die Karte und
    /// Erstattungen negativ.
    case card
    /// Alle Beträge positiv, die Richtung steht in der Buchungsart.
    case unsigned
}

extension AmountConvention {
    /// Was eine Zeile über die Sicht der Datei verrät.
    struct Evidence: Sendable {
        /// Betrag, wie er in der Datei steht.
        let amount: Decimal
        /// Ein Plus steht ausdrücklich davor oder dahinter.
        var hasPlus = false
        /// Soll/Haben steht am Betrag selbst („45,10 H"): sagt die Richtung
        /// dieser Zeile, egal aus welcher Sicht der Rest geschrieben ist.
        var isMarked = false
        /// Bekannte Richtung der Buchungsart; `nil`, wenn sie keine hat
        /// oder in beiden Sichten vorkommt.
        var isOutflow: Bool?
        var balance: Decimal?
    }

    struct Finding: Equatable, Sendable {
        let convention: AmountConvention
        /// Die Datei lässt beide Sichten zu. `convention` ist dann nur
        /// vorläufig, und der Nutzer muss entscheiden (#17).
        var isUncertain = false
    }

    static func detect(in rows: [Evidence]) -> Finding {
        let marked = rows.filter(\.isMarked)
        let open = rows.filter { !$0.isMarked && $0.amount != 0 }
        guard open.contains(where: { $0.amount < 0 || $0.hasPlus }) else {
            // Nur Gutschriften sind gekennzeichnet („25,00 CR"): Der Rest
            // sind Käufe. Sind nur Belastungen gekennzeichnet, umgekehrt.
            let credits = marked.contains { $0.amount > 0 }
            let debits = marked.contains { $0.amount < 0 }
            if !open.isEmpty, credits != debits { return Finding(convention: credits ? .card : .account) }
            return Finding(convention: debits ? .account : .unsigned)
        }

        // Ein ausdrückliches Plus kennzeichnet Geldeingänge. Sprechen die
        // Arten klar dagegen, muss der Nutzer entscheiden.
        let marksIncoming = open.contains { $0.amount > 0 && $0.hasPlus }

        // Buchungsarten mit klarer Richtung. Einzelne Ausreißer gibt es
        // immer (Erstattung als „Kartenzahlung"). Die Kontosicht ist der
        // Normalfall, für die Kartensicht braucht es eine klare Mehrheit.
        let known = open.filter { $0.isOutflow != nil }
        let cardVotes = known.count { ($0.amount > 0) == $0.isOutflow }
        let accountVotes = known.count - cardVotes
        if cardVotes > 2 * accountVotes {
            return marksIncoming ? Finding(convention: .account, isUncertain: true) : Finding(convention: .card)
        }
        if accountVotes > cardVotes { return Finding(convention: .account) }

        // Sinkt der Kontostand bei positiven Beträgen, sind es Abgänge.
        if balanceFollowsAmounts(in: rows) == false { return Finding(convention: .card) }

        // Auf einem Konto gibt es üblicherweise mehr Abgänge als Zugänge.
        let positive = open.count { $0.amount > 0 }
        let isUnusual = positive > open.count - positive
        return Finding(convention: .account, isUncertain: !marksIncoming && (!known.isEmpty || isUnusual))
    }

    /// Ob der laufende Kontostand um den Betrag steigt (`true`) oder fällt
    /// (`false`), vorwärts oder rückwärts gedruckt. `nil`, wenn die Zeilen
    /// das nicht durchgehend belegen.
    static func balanceFollowsAmounts(in rows: [Evidence]) -> Bool? {
        guard rows.count > 1, rows.allSatisfy({ $0.balance != nil }) else { return nil }
        func matches(sign: Decimal, reversed: Bool) -> Bool {
            let ordered = reversed ? rows.reversed() : rows
            return zip(ordered, ordered.dropFirst()).allSatisfy { previous, next in
                (previous.balance ?? 0) + sign * next.amount == next.balance
            }
        }
        let follows = matches(sign: 1, reversed: false) || matches(sign: 1, reversed: true)
        let opposes = matches(sign: -1, reversed: false) || matches(sign: -1, reversed: true)
        return follows == opposes ? nil : follows
    }
}
