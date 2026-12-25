import Foundation

struct MerchantResolution: Sendable, Equatable {
    let displayName: String
    let merchantID: UUID?
    let newMerchant: Merchant?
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
        Rule(keywords: ["APOTHEKE"], canonicalName: "Shop Apotheke"),
        Rule(keywords: ["INSTANT GAMING"], canonicalName: "Instant Gaming"),
        Rule(keywords: ["SHOKZ"], canonicalName: "Shokz")
    ]

    /// Schlüsselwörter einmal normalisiert und zerlegt, statt für jeden
    /// Händlernamen neu.
    private struct CompiledRule: Sendable {
        let needles: [[String]]
        let canonicalName: String

        init(_ rule: Rule) {
            needles = rule.keywords.map { MerchantKeyIndex.tokens(CategoryRuleEngine.normalizedKey($0)) }
            canonicalName = rule.canonicalName
        }
    }

    private static let compiledBuiltinRules = builtinRules.map(CompiledRule.init)

    private let rules: [CompiledRule]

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

    init() {
        rules = Self.compiledBuiltinRules
    }

    init(rules: [Rule]) {
        self.rules = rules.map(CompiledRule.init)
    }

    func normalizedKey(_ input: String) -> String {
        CategoryRuleEngine.normalizedKey(input)
    }

    func canonicalDisplayName(from rawDescriptor: String?) -> String? {
        guard var cleaned = rawDescriptor?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleaned.isEmpty else { return nil }

        let key = normalizedKey(cleaned)
        guard !key.isEmpty else { return nil }

        let keyTokens = key.split(separator: " ")
        for rule in rules
        where rule.needles.contains(where: { CategoryRuleEngine.containsTokenSequence(keyTokens, $0) }) {
            return rule.canonicalName
        }

        // Kartenauszüge hängen Metadaten („Location: …", „Original: …", „Card ending …")
        // direkt an die Beschreibung an. Für den Fallback-Händlernamen zählt nur der
        // Teil davor.
        let metadataMarkers = ["Location:", "Original:", "Card ending"]
        for marker in metadataMarkers {
            if let range = cleaned.range(of: marker, options: [.caseInsensitive]) {
                let prefix = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    cleaned = prefix
                }
            }
        }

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

    func resolve(
        rawDescriptor: String?,
        knownMerchants: [Merchant]
    ) -> MerchantResolution {
        var index = MerchantKeyIndex(knownMerchants)
        return resolve(rawDescriptor: rawDescriptor, index: &index)
    }

    /// Wie oben, aber mit vorberechneten Händler-Schlüsseln: Beim Import
    /// wird nicht für jede Zeile jeder Händlername neu normalisiert. Neue
    /// oder ergänzte Händler trägt der Aufrufer per `index.upsert` nach.
    func resolve(
        rawDescriptor: String?,
        index: inout MerchantKeyIndex
    ) -> MerchantResolution {
        guard let rawDescriptor,
              let displayName = canonicalDisplayName(from: rawDescriptor) else {
            let fallback = rawDescriptor?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MerchantResolution(
                displayName: (fallback?.isEmpty == false) ? fallback! : "Unbekannt",
                merchantID: nil,
                newMerchant: nil,
                merchantToUpsert: nil
            )
        }

        let descriptorKey = normalizedKey(rawDescriptor)
        let descriptorTokens = descriptorKey.split(separator: " ")
        let displayKey = normalizedKey(displayName)

        for entry in index.entries {
            let merchant = entry.merchant
            for (candidateKey, candidateTokens) in zip(entry.keys, entry.keyTokens) {
                guard !candidateKey.isEmpty else { continue }

                if CategoryRuleEngine.containsTokenSequence(descriptorTokens, candidateTokens)
                    || displayKey == candidateKey {
                    var updatedMerchant = merchant
                    let alreadyKnown = entry.keys.contains(descriptorKey)
                    if !alreadyKnown {
                        updatedMerchant.aliases.append(rawDescriptor.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    return MerchantResolution(
                        displayName: merchant.displayName,
                        merchantID: merchant.id,
                        newMerchant: nil,
                        merchantToUpsert: alreadyKnown ? nil : updatedMerchant
                    )
                }
            }
        }

        let trimmedDescriptor = rawDescriptor.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = descriptorKey == displayKey ? [] : [trimmedDescriptor]
        let newMerchant = Merchant(displayName: displayName, aliases: aliases)
        return MerchantResolution(
            displayName: displayName,
            merchantID: newMerchant.id,
            newMerchant: newMerchant,
            merchantToUpsert: newMerchant
        )
    }
}

/// Händler mit vorberechneten, normalisierten Namen und Aliassen, in der
/// Reihenfolge der Liste (der erste Treffer gewinnt wie bisher).
struct MerchantKeyIndex: Sendable {
    struct Entry: Sendable {
        let merchant: Merchant
        let keys: [String]
        /// `keys`, in Wörter zerlegt (gleiche Reihenfolge).
        let keyTokens: [[String]]
    }

    private(set) var entries: [Entry]
    private var positions: [Merchant.ID: Int]

    init(_ merchants: [Merchant]) {
        entries = merchants.map(Self.entry)
        positions = Dictionary(merchants.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var merchants: [Merchant] { entries.map(\.merchant) }

    /// Ergänzt einen neuen oder ersetzt einen bekannten Händler.
    mutating func upsert(_ merchant: Merchant) {
        if let position = positions[merchant.id] {
            entries[position] = Self.entry(merchant)
        } else {
            positions[merchant.id] = entries.count
            entries.append(Self.entry(merchant))
        }
    }

    private static func entry(_ merchant: Merchant) -> Entry {
        let keys = ([merchant.displayName] + merchant.aliases).map(CategoryRuleEngine.normalizedKey)
        return Entry(merchant: merchant, keys: keys, keyTokens: keys.map(tokens))
    }

    static func tokens(_ key: String) -> [String] {
        key.split(separator: " ").map(String.init)
    }
}
