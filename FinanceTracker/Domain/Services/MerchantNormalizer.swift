import Foundation

struct MerchantResolution: Sendable, Equatable {
    /// `nil`, wenn der Bankumsatz keinen Händler nennt.
    let displayName: String?
    let merchantID: UUID?
    let merchantToUpsert: Merchant?
}

struct MerchantNormalizer: Sendable {
    struct Rule: Sendable {
        /// Schlüsselwörter, einmal normalisiert und zerlegt.
        let keywords: [[String]]
        let canonicalName: String

        init(keywords: [String], canonicalName: String) {
            self.keywords = keywords.map { CategoryRuleEngine.tokens(CategoryRuleEngine.normalizedKey($0)) }
            self.canonicalName = canonicalName
        }
    }

    static let builtinRules: [Rule] = [
        Rule(keywords: ["REWE"], canonicalName: "REWE"),
        Rule(keywords: ["BILLA"], canonicalName: "BILLA"),
        Rule(keywords: ["SPAR DANKT", "SPAR"], canonicalName: "SPAR"),
        Rule(keywords: ["LIDL"], canonicalName: "LIDL"),
        Rule(keywords: ["HOFER"], canonicalName: "HOFER"),
        Rule(keywords: ["AMZN", "AMAZON"], canonicalName: "Amazon"),
        Rule(keywords: ["SPOTIFY"], canonicalName: "Spotify"),
        Rule(keywords: ["NETFLIX"], canonicalName: "Netflix"),
        Rule(keywords: ["SHELL"], canonicalName: "Shell"),
        Rule(keywords: ["WIENER LINIEN"], canonicalName: "Wiener Linien"),
        Rule(keywords: ["APPLE.COM", "APPLE", "ITUNES"], canonicalName: "Apple"),
        Rule(keywords: ["DM DROGERIE", "DM"], canonicalName: "dm"),
        Rule(keywords: ["MCDONALDS", "MCDONALD'S", "MCDONALD"], canonicalName: "McDonald's"),
        // Vor „Uber“: Essen, keine Fahrt.
        Rule(keywords: ["UBER EATS", "UBEREATS"], canonicalName: "Uber Eats"),
        Rule(keywords: ["UBER"], canonicalName: "Uber"),
        Rule(keywords: ["BOLT"], canonicalName: "Bolt"),
        Rule(keywords: ["ZALANDO"], canonicalName: "Zalando"),
        Rule(keywords: ["MEDIAMARKT", "MEDIA MARKT"], canonicalName: "MediaMarkt"),
        Rule(keywords: ["ADOBE"], canonicalName: "Adobe"),
        Rule(keywords: ["MAGENTA TELEKOM"], canonicalName: "Magenta Telekom"),
        Rule(keywords: ["WIEN ENERGIE"], canonicalName: "Wien Energie"),
        Rule(keywords: ["VAPIANO"], canonicalName: "Vapiano"),
        Rule(keywords: ["FITINN"], canonicalName: "Fitinn"),
        Rule(keywords: ["OEBB", "ÖBB"], canonicalName: "ÖBB"),
        Rule(keywords: ["OMV"], canonicalName: "OMV"),
        Rule(keywords: ["BANKOMAT"], canonicalName: "Bankomat"),
        Rule(keywords: ["SHOP APOTHEKE"], canonicalName: "Shop Apotheke"),
        Rule(keywords: ["INSTANT GAMING"], canonicalName: "Instant Gaming"),
        Rule(keywords: ["SHOKZ"], canonicalName: "Shokz")
    ]

    static let maxFallbackWords = 4

    static let legalFormTokens: Set<String> = [
        "GMBH", "MBH", "AG", "KG", "KGAA", "SE", "UG", "OHG", "EV", "CO", "COKG",
        "SCA", "SARL", "SA", "SAS", "SRL", "SPA", "LTD", "LIMITED", "INC", "LLC", "PLC",
        "BV", "NV", "AB", "AS", "OY", "ET", "CIE"
    ]

    /// „S.à r.l.," → „SARL": Punkte, Kommas und Akzente zählen nicht.
    static func legalFormKey(_ token: String) -> String {
        token.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .uppercased()
            .filter { $0.isLetter }
    }

    /// Kartenauszüge hängen Metadaten („Location: …", „Original: …", „Card ending …")
    /// direkt an die Beschreibung an. Als Händlername zählt nur der Teil davor.
    static func removingCardMetadata(from text: String) -> String {
        var name = text
        for marker in ["Location:", "Original:", "Card ending"] {
            if let range = name.range(of: marker, options: .caseInsensitive) {
                let prefix = name[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty { name = prefix }
            }
        }
        return name
    }

    func canonicalDisplayName(from rawDescriptor: String?) -> String? {
        guard var cleaned = rawDescriptor?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty else { return nil }

        let key = CategoryRuleEngine.normalizedKey(cleaned)
        guard !key.isEmpty else { return nil }

        let keyTokens = key.split(separator: " ")
        if let rule = Self.builtinRules.first(where: { rule in
            rule.keywords.contains { CategoryRuleEngine.containsTokenSequence(keyTokens, $0) }
        }) {
            return rule.canonicalName
        }

        cleaned = Self.removingCardMetadata(from: cleaned)

        let tokens = cleaned
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        // Ohne Filialnummern, Einzelzeichen und Rechtsformen („GmbH",
        // „S.C.A"), sonst bliebe von „urban - homes for students GmbH" nur
        // „urban homes for" übrig.
        let meaningful = tokens.filter { token in
            token.rangeOfCharacter(from: .decimalDigits) == nil
                && token.count >= 2
                && !Self.legalFormTokens.contains(Self.legalFormKey(token))
        }
        if !meaningful.isEmpty {
            cleaned = meaningful.prefix(Self.maxFallbackWords).joined(separator: " ")
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cleaned
    }

    /// Mit vorberechneten Händler-Schlüsseln: Beim Import
    /// wird nicht für jede Zeile jeder Händlername neu normalisiert. Neue
    /// oder ergänzte Händler trägt der Aufrufer per `index.upsert` nach.
    func resolve(
        rawDescriptor: String?,
        index: MerchantKeyIndex
    ) -> MerchantResolution {
        guard let rawDescriptor,
              let displayName = canonicalDisplayName(from: rawDescriptor) else {
            let fallback = rawDescriptor?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MerchantResolution(
                displayName: fallback?.isEmpty == false ? fallback : nil,
                merchantID: nil,
                merchantToUpsert: nil
            )
        }

        let descriptorKey = CategoryRuleEngine.normalizedKey(rawDescriptor)
        let displayKey = CategoryRuleEngine.normalizedKey(displayName)

        if let entry = index.bestMatch(descriptorKey: descriptorKey, displayKey: displayKey) {
            var updatedMerchant = entry.merchant
            let alreadyKnown = entry.keys.contains(descriptorKey)
            if !alreadyKnown {
                updatedMerchant.aliases.append(rawDescriptor.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return MerchantResolution(
                displayName: entry.merchant.displayName,
                merchantID: entry.merchant.id,
                merchantToUpsert: alreadyKnown ? nil : updatedMerchant
            )
        }

        let trimmedDescriptor = rawDescriptor.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = descriptorKey == displayKey ? [] : [trimmedDescriptor]
        // Kennung aus dem Namen: Lesen zwei Geräte denselben Umsatz ein,
        // legen beide denselben Händler an statt zweier gleichnamiger.
        let newMerchant = Merchant(
            id: UUID(stableSeed: "financetracker.merchant|\(displayKey.isEmpty ? descriptorKey : displayKey)", prefix: "000000CD"),
            displayName: displayName,
            aliases: aliases
        )
        return MerchantResolution(
            displayName: displayName,
            merchantID: newMerchant.id,
            merchantToUpsert: newMerchant
        )
    }
}

/// Händler mit vorberechneten, normalisierten Namen und Aliassen.
struct MerchantKeyIndex: Sendable {
    struct Entry: Sendable {
        let merchant: Merchant
        let keys: [String]
    }

    /// Ein Name oder Alias, fertig zerlegt für den Vergleich.
    private struct Key: Sendable {
        let text: String
        let tokens: [String]
        let length: Int
        let isGeneric: Bool
        /// Stelle des Händlers in `entries`.
        let position: Int

        init(_ text: String, position: Int) {
            self.text = text
            tokens = CategoryRuleEngine.tokens(text)
            length = text.count
            isGeneric = tokens.allSatisfy(MerchantKeyIndex.genericTokens.contains)
            self.position = position
        }

        /// Der längere Treffer gilt, bei gleicher Länge der frühere Händler.
        func isPreferred(to other: Key) -> Bool {
            length != other.length ? length > other.length : position < other.position
        }
    }

    /// Wörter, die eine Art von Geschäft nennen, keinen Händler. Ein Name
    /// nur aus ihnen („Apotheke") steckt in vielen fremden Namen und gilt
    /// deshalb nur bei Gleichheit.
    private static let genericTokens: Set<String> = [
        "APOTHEKE", "PHARMACY", "HOTEL", "HOSTEL", "PENSION", "RESTAURANT", "GASTHAUS", "GASTHOF", "CAFE", "BAR",
        "PIZZERIA", "IMBISS", "KIOSK", "TRAFIK", "BACKEREI", "KONDITOREI", "METZGEREI", "FLEISCHEREI", "FRISEUR",
        "SUPERMARKT", "SUPERMARKET", "MARKT", "SHOP", "STORE", "TANKSTELLE", "PARKHAUS", "PARKING", "TAXI",
        "PRAXIS", "MUSEUM", "KINO", "GARAGE", "BANK"
    ]

    private static let builtinKeys = Set(MerchantNormalizer.builtinRules.map { CategoryRuleEngine.normalizedKey($0.canonicalName) })

    private(set) var entries: [Entry]
    private var positions: [Merchant.ID: Int] = [:]
    /// Nach dem ersten Wort: Ein Text wird nur mit den Namen verglichen, die
    /// mit einem seiner Wörter beginnen, nicht mit jedem Händler.
    private var keysByFirstToken: [String: [Key]] = [:]

    init(_ merchants: [Merchant]) {
        entries = []
        for merchant in merchants { upsert(merchant) }
    }

    /// Ergänzt einen neuen oder ersetzt einen bekannten Händler.
    mutating func upsert(_ merchant: Merchant) {
        let entry = Entry(
            merchant: merchant,
            keys: ([merchant.displayName] + merchant.aliases).map(CategoryRuleEngine.normalizedKey)
        )
        let position = positions[merchant.id] ?? entries.count
        if position < entries.count {
            for firstToken in Set(entries[position].keys.compactMap { CategoryRuleEngine.tokens($0).first }) {
                keysByFirstToken[firstToken]?.removeAll { $0.position == position }
            }
            entries[position] = entry
        } else {
            positions[merchant.id] = position
            entries.append(entry)
        }
        for key in entry.keys.map({ Key($0, position: position) }) {
            guard let firstToken = key.tokens.first else { continue }
            keysByFirstToken[firstToken, default: []].append(key)
        }
    }

    /// Der Händler, dessen Name oder Alias im Text steht. Von mehreren gilt
    /// der genaueste, also der mit dem längsten Treffer. Ein bekannter
    /// Händler, dessen Name nur ein Teil eines anderen bekannten ist
    /// („Uber“ in „Uber Eats“), zählt nicht.
    func bestMatch(descriptorKey: String, displayKey: String) -> Entry? {
        let descriptorTokens = descriptorKey.split(separator: " ")
        let displayTokens = displayKey.split(separator: " ")
        let isBuiltinName = Self.builtinKeys.contains(displayKey)
        var best: Key?
        for firstToken in Set(descriptorTokens + displayTokens.prefix(1)) {
            for key in keysByFirstToken[String(firstToken)] ?? [] where best.map(key.isPreferred) ?? true {
                if isBuiltinName, key.text != displayKey, Self.builtinKeys.contains(key.text),
                   CategoryRuleEngine.containsTokenSequence(displayTokens, key.tokens) { continue }
                if key.text == displayKey || key.text == descriptorKey
                    || (!key.isGeneric && CategoryRuleEngine.containsTokenSequence(descriptorTokens, key.tokens)) {
                    best = key
                }
            }
        }
        return best.map { entries[$0.position] }
    }
}
