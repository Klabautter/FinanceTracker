import Foundation

struct MerchantResolution: Sendable, Equatable {
    /// `nil`, wenn der Bankumsatz keinen Händler nennt.
    let displayName: String?
    let merchantID: UUID?
    let merchantToUpsert: Merchant?
}

struct MerchantNormalizer: Sendable {
    struct Rule: Sendable {
        let keywords: [String]
        let canonicalName: String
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

        for rule in Self.builtinRules {
            for keyword in rule.keywords {
                if CategoryRuleEngine.containsTokenSequence(key, CategoryRuleEngine.normalizedKey(keyword)) {
                    return rule.canonicalName
                }
            }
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
        var merchant: Merchant
        var keys: [String]
    }

    /// Wörter, die eine Art von Geschäft nennen, keinen Händler. Ein Name
    /// nur aus ihnen („Apotheke") steckt in vielen fremden Namen und gilt
    /// deshalb nur bei Gleichheit.
    private static let genericTokens: Set<Substring> = [
        "APOTHEKE", "PHARMACY", "HOTEL", "HOSTEL", "PENSION", "RESTAURANT", "GASTHAUS", "GASTHOF", "CAFE", "BAR",
        "PIZZERIA", "IMBISS", "KIOSK", "TRAFIK", "BACKEREI", "KONDITOREI", "METZGEREI", "FLEISCHEREI", "FRISEUR",
        "SUPERMARKT", "SUPERMARKET", "MARKT", "SHOP", "STORE", "TANKSTELLE", "PARKHAUS", "PARKING", "TAXI",
        "PRAXIS", "MUSEUM", "KINO", "GARAGE", "BANK"
    ]

    private(set) var entries: [Entry]
    private var positions: [Merchant.ID: Int]

    init(_ merchants: [Merchant]) {
        entries = merchants.map(Self.entry)
        positions = Dictionary(merchants.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Ergänzt einen neuen oder ersetzt einen bekannten Händler.
    mutating func upsert(_ merchant: Merchant) {
        if let position = positions[merchant.id] {
            entries[position] = Self.entry(merchant)
        } else {
            positions[merchant.id] = entries.count
            entries.append(Self.entry(merchant))
        }
    }

    /// Der Händler, dessen Name oder Alias im Text steht. Von mehreren gilt
    /// der genaueste, also der mit dem längsten Treffer.
    func bestMatch(descriptorKey: String, displayKey: String) -> Entry? {
        var best: (entry: Entry, length: Int)?
        for entry in entries {
            for key in entry.keys where !key.isEmpty && key.count > (best?.length ?? 0) {
                let isMatch = key == displayKey || key == descriptorKey
                    || (CategoryRuleEngine.containsTokenSequence(descriptorKey, key)
                        && !key.split(separator: " ").allSatisfy(Self.genericTokens.contains))
                if isMatch { best = (entry, key.count) }
            }
        }
        return best?.entry
    }

    private static func entry(_ merchant: Merchant) -> Entry {
        Entry(
            merchant: merchant,
            keys: ([merchant.displayName] + merchant.aliases).map(CategoryRuleEngine.normalizedKey)
        )
    }
}
