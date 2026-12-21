import Foundation
import NaturalLanguage

/// Erkennt, ob ein Händlername eigentlich eine Person ist („Erika
/// Mustermann"). Bei Personen ist jede Überweisung etwas anderes:
/// eine Händler-Regel würde künftige Buchungen falsch zuordnen.
///
/// Die Entscheidung ist dreiwertig, damit fehlende Sprachdaten nicht als
/// „keine Person" durchgehen: Ohne NLTagger-Namensmodell (z. B. in manchen
/// iOS-Simulatoren) liefert der Tagger für jedes Wort nur `.otherWord`.
///
/// Reihenfolge:
/// 1. Form: 2–4 Wörter aus Buchstaben, sonst `.notPerson`.
/// 2. Firmenmerkmale (Rechtsform, Branchenwort, Akronym) → `.notPerson`.
/// 3. Bekannter Vorname an Vornamensposition → `.person` (deterministisch,
///    unabhängig von Sprachdaten).
/// 4. NLTagger-Namensmodell, nur wenn es nachweislich verfügbar ist.
///    Ohne Modell bleibt ein namensförmiger Text `.undetermined`.
enum PersonNameDetector {
    enum Classification: Equatable, Sendable {
        case person
        case notPerson
        /// Sieht aus wie ein Name, lässt sich aber weder über den Vornamen
        /// noch über Sprachdaten bestätigen oder ausschließen.
        case undetermined
    }

    /// Was das Namensmodell über einen Text sagt.
    enum NameTagEvidence: Equatable, Sendable {
        /// Kein Namensmodell verfügbar oder es erkennt nicht einmal einen
        /// Referenznamen: keine Aussage möglich.
        case unavailable
        /// Alle Wörter gehören zu Personennamen.
        case personalName
        /// Das Modell erkennt Ort oder Organisation.
        case otherName
        /// Das Modell arbeitet, sieht aber keinen Personennamen.
        case noPersonalName
    }

    /// `true` nur bei sicherer Erkennung als Person.
    static func isPersonName(_ name: String) -> Bool {
        classify(name) == .person
    }

    static func classify(
        _ name: String,
        nameTags: (String) -> NameTagEvidence = naturalLanguageEvidence
    ) -> Classification {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
        guard (2...4).contains(words.count),
              trimmed.allSatisfy({ $0.isLetter || $0.isWhitespace || $0 == "," || $0 == "-" || $0 == "." || $0 == "'" })
        else { return .notPerson }

        // Banken liefern Namen teils komplett groß oder klein geschrieben.
        let uniformCase = trimmed.uppercased() == trimmed || trimmed.lowercased() == trimmed
        for word in words {
            if isCompanyMarker(word) { return .notPerson }
            let letters = word.filter(\.isLetter)
            guard let first = letters.first else { return .notPerson }
            if uniformCase { continue }
            if nameParticles.contains(word.lowercased()) { continue }
            guard first.isUppercase else { return .notPerson }
            // „DB", „AOK", „IKEA" neben normal geschriebenen Wörtern;
            // Initialen mit Punkt („J.R.") zählen nicht als Akronym.
            if !word.contains("."), (2...5).contains(letters.count), letters.uppercased() == letters {
                return .notPerson
            }
        }

        if firstNameCandidates(in: trimmed).contains(where: isKnownGivenName) {
            return .person
        }

        switch nameTags(trimmed) {
        case .personalName: return .person
        case .otherName, .noPersonalName: return .notPerson
        case .unavailable: return .undetermined
        }
    }

    /// Kleingeschriebene Namenszusätze („Anna von Bergen").
    private static let nameParticles: Set<String> = [
        "von", "vom", "van", "zu", "zur", "der", "den", "de", "di", "da", "du", "la", "le", "ten", "ter",
    ]

    // MARK: - Firmenmerkmale

    private static func isCompanyMarker(_ word: String) -> Bool {
        let token = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".-'"))
        let compact = token.replacingOccurrences(of: ".", with: "")
        if legalForms.contains(compact) || businessWords.contains(token) { return true }
        return businessSuffixes.contains { token.count > $0.count && token.hasSuffix($0) }
    }

    private static let legalForms: Set<String> = [
        "gmbh", "mbh", "ag", "kg", "kgaa", "ohg", "ug", "se", "ev", "eg", "gbr", "co",
        "ltd", "inc", "llc", "llp", "plc", "corp", "sa", "sas", "sarl", "srl", "spa",
        "bv", "nv", "ab", "as", "oy", "aps",
    ]

    private static let businessWords: Set<String> = [
        "bank", "kasse", "sparkasse", "versicherung", "online", "vertrieb", "service",
        "services", "shop", "store", "markt", "group", "gruppe", "holding", "verlag",
        "apotheke", "restaurant", "hotel", "café", "cafe", "bäckerei", "tankstelle",
        "energie", "telekom", "mobile", "media", "digital", "solutions", "systems",
        "international", "deutschland", "germany", "europe", "payments", "pay", "club",
        "verein", "stiftung", "finanzamt", "stadt", "gemeinde", "amt", "kliniken",
        "klinikum", "klinik", "praxis", "studio", "salon", "center", "zentrum", "handel",
        "logistik", "consulting", "software", "technik", "immobilien", "hausverwaltung",
        "versand", "markets", "foods", "werke", "net", "web", "tech", "werkstatt",
        "kanzlei", "agentur", "drogerie", "bistro", "pizzeria", "imbiss", "kiosk",
        "metzgerei", "gärtnerei", "reinigung", "laden", "schule",
    ]

    /// Zusammensetzungen wie „Krankenkasse", „Volksbank", „Stadtwerke", „Hundesalon".
    private static let businessSuffixes: [String] = [
        "kasse", "bank", "versicherung", "werke", "markt", "handel", "service",
        "verwaltung", "verlag", "apotheke", "technik", "vertrieb", "zentrum",
        "salon", "studio", "praxis", "shop", "laden", "werkstatt", "kanzlei",
        "agentur", "klinik", "handlung", "schule", "bäckerei", "metzgerei",
        "gärtnerei", "druckerei", "brauerei", "reinigung", "drogerie",
    ]

    // MARK: - Vornamen

    /// Wörter, an denen ein Vorname steht: das erste Wort, das erste Wort nach
    /// einem Komma („Schmidt, Anna") und jeweils der erste Teil eines
    /// Doppelnamens („Anna-Lena").
    private static func firstNameCandidates(in name: String) -> [String] {
        let parts = name.split(separator: ",", omittingEmptySubsequences: true)
        return parts.compactMap { part in
            part.split(whereSeparator: \.isWhitespace).first
                .flatMap { $0.split(separator: "-").first }
                .map { String($0).lowercased() }
        }
    }

    private static func isKnownGivenName(_ token: String) -> Bool {
        givenNames.contains(token)
    }

    /// Häufige Vornamen im deutschsprachigen Raum. Bewusst ohne Namen, die
    /// zugleich verbreitete Marken sind (Hugo, Otto, Mercedes, Peter-Hahn …).
    private static let givenNames: Set<String> = [
        // weiblich
        "anna", "anne", "andrea", "angelika", "anja", "anke", "annette", "antje",
        "barbara", "bärbel", "birgit", "brigitte", "carina", "carolin", "caroline",
        "charlotte", "christa", "christina", "christine", "claudia", "cornelia",
        "daniela", "diana", "doris", "elena", "elisabeth", "ella", "emilia", "emily",
        "emma", "erika", "eva", "franziska", "gabriele", "gisela", "hannah", "hanna",
        "heike", "helga", "ilse", "ines", "ingrid", "irina", "jana", "janina", "jasmin",
        "jennifer", "jessica", "johanna", "julia", "juliane", "jutta", "karin",
        "katharina", "kathrin", "katrin", "kerstin", "klara", "kristina", "laura",
        "lea", "lena", "leonie", "lina", "lisa", "luisa", "lydia", "manuela", "maria",
        "marie", "marina", "marion", "martina", "melanie", "mia", "michaela", "miriam",
        "monika", "nadine", "natalie", "nicole", "nina", "olga", "petra", "renate",
        "ricarda", "sabine", "sabrina", "sandra", "sarah", "sara", "silke", "simone",
        "sofia", "sophie", "stefanie", "stephanie", "susanne", "svenja", "tanja",
        "theresa", "ulrike", "ursula", "ute", "vanessa", "vera", "verena", "yvonne",
        // männlich
        "alexander", "andreas", "anton", "bastian", "benjamin", "bernd", "björn",
        "christian", "christoph", "daniel", "david", "dennis", "dieter", "dirk",
        "dominik", "elias", "emil", "erik", "fabian", "felix", "finn", "florian",
        "frank", "friedrich", "georg", "gerhard", "günter", "hans", "harald", "heinz",
        "helmut", "henrik", "jakob", "jan", "jannik", "jens", "joachim", "johannes",
        "jonas", "jörg", "julian", "jürgen", "kai", "karl", "klaus", "konstantin",
        "lars", "leon", "lukas", "luca", "manfred", "marc", "marcel", "marco", "mario",
        "markus", "marcus", "martin", "matthias", "max", "maximilian", "michael",
        "moritz", "niklas", "nico", "nils", "noah", "oliver", "pascal", "patrick",
        "paul", "philipp", "rainer", "ralf", "reinhard", "robert", "rolf", "sascha",
        "sebastian", "simon", "stefan", "stephan", "sven", "thomas", "thorsten",
        "tim", "timo", "tobias", "torsten", "uwe", "volker", "walter", "werner",
        "wolfgang", "yannick",
    ]

    // MARK: - NaturalLanguage

    /// Ein Name, den jedes funktionierende Namensmodell erkennt. Erkennt der
    /// Tagger ihn nicht, fehlen die Sprachdaten – dann ist auch ein
    /// „kein Name" für den eigentlichen Text wertlos.
    private static let referenceName = "Angela Merkel"

    static func naturalLanguageEvidence(_ text: String) -> NameTagEvidence {
        guard NLTagger.availableTagSchemes(for: .word, language: .german).contains(.nameType)
            || NLTagger.availableTagSchemes(for: .word, language: .english).contains(.nameType)
        else { return .unavailable }
        let reference = tags(for: referenceName)
        guard !reference.isEmpty, reference.allSatisfy({ $0 == .personalName }) else { return .unavailable }

        let tags = tags(for: text)
        if !tags.isEmpty, tags.allSatisfy({ $0 == .personalName }) { return .personalName }
        if tags.contains(where: { $0 == .placeName || $0 == .organizationName }) { return .otherName }
        return .noPersonalName
    }

    private static func tags(for text: String) -> [NLTag?] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var result: [NLTag?] = []
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { tag, _ in
            result.append(tag)
            return true
        }
        return result
    }
}
