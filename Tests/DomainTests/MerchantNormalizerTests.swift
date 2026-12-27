import Foundation
import Testing

@testable import FinanceTracker

@Suite("MerchantNormalizer")
struct MerchantNormalizerTests {
    private let normalizer = MerchantNormalizer()

    @Test("Bekannte Varianten werden zu kanonischen Namen")
    func canonicalMapping() throws {
        #expect(try #require(normalizer.canonicalDisplayName(from: "AMZN MKTP DE*AB123")) == "Amazon")
        #expect(try #require(normalizer.canonicalDisplayName(from: "AMAZON EU SARL")) == "Amazon")
        #expect(try #require(normalizer.canonicalDisplayName(from: "Amazon")) == "Amazon")

        #expect(try #require(normalizer.canonicalDisplayName(from: "REWE SAGT DANKE 832741 MUENCHEN")) == "REWE")
        #expect(try #require(normalizer.canonicalDisplayName(from: "REWE MARKT 72191")) == "REWE")

        #expect(try #require(normalizer.canonicalDisplayName(from: "APPLE.COM/BILL ITUNES.COM")) == "Apple")

        #expect(try #require(normalizer.canonicalDisplayName(from: "MCDONALDS 155")) == "McDonald's")
        #expect(try #require(normalizer.canonicalDisplayName(from: "SPAR MARKT 12")) == "SPAR")
        #expect(try #require(normalizer.canonicalDisplayName(from: "dm drogerie 123")) == "dm")
    }

    @Test("Uber Eats ist Essen, keine Fahrt, auch wenn Uber schon bekannt ist")
    func uberEats() {
        #expect(normalizer.canonicalDisplayName(from: "UBER *EATS HELP.UBER.COM") == "Uber Eats")
        let known = MerchantKeyIndex([Merchant(displayName: "Uber", aliases: [])])
        #expect(normalizer.resolve(rawDescriptor: "UBER *EATS", index: known).displayName == "Uber Eats")
        #expect(normalizer.resolve(rawDescriptor: "UBER *TRIP", index: known).displayName == "Uber")
    }

    @Test("Kurze Händlernamen matchen keine längeren Wort-Tokens")
    func tokenBoundaries() throws {
        #expect(try #require(normalizer.canonicalDisplayName(from: "SPARKASSE MUENCHEN")) != "SPAR")
        #expect(try #require(normalizer.canonicalDisplayName(from: "ÜBERWEISUNG MIETE")) != "Uber")
        #expect(try #require(normalizer.canonicalDisplayName(from: "UBER TRIP")) == "Uber")
    }

    @Test("Jede Apotheke ist ein eigener Händler, nur Shop Apotheke heißt so")
    func pharmaciesStaySeparate() {
        #expect(normalizer.canonicalDisplayName(from: "SHOP-APOTHEKE EUROPE 4711") == "Shop Apotheke")
        #expect(normalizer.canonicalDisplayName(from: "GASOMETER APOTHEKE") == "GASOMETER APOTHEKE")

        let gasometer = normalizer.resolve(rawDescriptor: "GASOMETER APOTHEKE", index: MerchantKeyIndex([]))
        let index = MerchantKeyIndex([gasometer.merchantToUpsert].compactMap { $0 })
        let lion = normalizer.resolve(rawDescriptor: "Löwen Apotheke Wien", index: index)
        #expect(lion.displayName == "Löwen Apotheke Wien")
        #expect(lion.merchantID != gasometer.merchantID)
    }

    @Test("Zwei Geräte geben demselben neuen Händler dieselbe Kennung")
    func newMerchantHasStableID() {
        let first = normalizer.resolve(rawDescriptor: "Café Muster 12", index: MerchantKeyIndex([]))
        let second = normalizer.resolve(rawDescriptor: "Café Muster 12", index: MerchantKeyIndex([]))
        let other = normalizer.resolve(rawDescriptor: "Café Anders", index: MerchantKeyIndex([]))
        #expect(first.merchantID != nil)
        #expect(first.merchantID == second.merchantID)
        #expect(first.merchantID != other.merchantID)
    }

    @Test("Der genaueste Händler gewinnt, eine bloße Geschäftsart nur bei Gleichheit", arguments: [false, true])
    func mostSpecificMerchantWins(reversed: Bool) {
        let merchants = ["Apotheke", "Muster", "Muster Bau"].map { Merchant(displayName: $0) }
        let index = MerchantKeyIndex(reversed ? merchants.reversed() : merchants)
        func name(_ text: String) -> String? { normalizer.resolve(rawDescriptor: text, index: index).displayName }
        #expect(name("MUSTER BAU GMBH WIEN") == "Muster Bau")
        #expect(name("MUSTER WIEN") == "Muster")
        #expect(name("Apotheke") == "Apotheke")
        #expect(name("LINDEN APOTHEKE") != "Apotheke")
    }

    @Test("Ein geänderter Händler trifft nur noch mit seinen aktuellen Namen")
    func upsertReplacesKeys() {
        var merchant = Merchant(displayName: "Muster", aliases: ["Linden Laden"])
        var index = MerchantKeyIndex([Merchant(displayName: "Anders"), merchant])
        #expect(index.bestMatch(descriptorKey: "LINDEN LADEN WIEN", displayKey: "")?.merchant.id == merchant.id)

        merchant.aliases = ["Ahorn Laden"]
        index.upsert(merchant)
        #expect(index.bestMatch(descriptorKey: "LINDEN LADEN WIEN", displayKey: "") == nil)
        #expect(index.bestMatch(descriptorKey: "WIEN AHORN LADEN", displayKey: "")?.merchant == merchant)
        #expect(index.bestMatch(descriptorKey: "MUSTER WIEN", displayKey: "")?.merchant == merchant)
    }

    @Test("Ohne Banktext gibt es keinen Händlernamen, auch keinen Platzhalter")
    func missingDescriptorHasNoName() {
        for descriptor in [nil, "", "  "] as [String?] {
            #expect(normalizer.resolve(rawDescriptor: descriptor, index: MerchantKeyIndex([])).displayName == nil)
        }
        var transaction = Transaction(accountID: UUID(), source: .openBanking, amount: Money(amount: -1, currency: .eur))
        #expect(transaction.merchantName == nil)
        #expect(transaction.effectiveMerchantName == String(localized: "Unbekannt"))
        // So haben es frühere Versionen gespeichert.
        transaction.merchantDisplayName = "Unbekannt"
        #expect(transaction.merchantName == nil)
        #expect(transaction.effectiveMerchantName == String(localized: "Unbekannt"))
        #expect(ReviewQueueBuilder().buildItems(transactions: [transaction], baseCurrency: .eur)
            .contains { $0.reason == .unknownMerchant })
    }

    @Test("Unbekannte Deskriptoren: Ziffern-Tokens entfernt, Rest erhalten")
    func unknownFallback() throws {
        let result = try #require(normalizer.canonicalDisplayName(from: "HP*INSTANT GAMING 4711"))
        #expect(result.contains("INSTANT GAMING") || result.contains("Instant Gaming"))

        #expect(normalizer.canonicalDisplayName(from: "123456") != nil)
        #expect(normalizer.canonicalDisplayName(from: "") == nil)
    }

    @Test("Resolve matcht bekannte Händler über Aliases und Kanonisch-Namen")
    func resolveAgainstKnown() {
        let reweID = UUID()
        let known = [
            Merchant(id: reweID, displayName: "REWE", aliases: ["REWE SAGT DANKE"]),
            Merchant(displayName: "Amazon", aliases: ["AMZN MKTP DE"])
        ]

        let byAlias = normalizer.resolve(rawDescriptor: "REWE SAGT DANKE 998171 MUENCHEN", index: MerchantKeyIndex(known))
        #expect(byAlias.merchantID == reweID)
        #expect(byAlias.displayName == "REWE")
        #expect(byAlias.merchantToUpsert?.aliases.contains("REWE SAGT DANKE 998171 MUENCHEN") == true)

        let byCanonical = normalizer.resolve(rawDescriptor: "AMZN MKTP DE*99", index: MerchantKeyIndex(known))
        #expect(byCanonical.merchantID == known[1].id)
    }

    @Test("Unbekannter Deskriptor erzeugt neuen Merchant-Kandidaten")
    func resolveCreatesNew() {
        let resolution = normalizer.resolve(rawDescriptor: "Totally New Shop 12", index: MerchantKeyIndex([]))

        #expect(resolution.merchantID != nil)
        #expect(resolution.displayName == resolution.merchantToUpsert?.displayName)
        #expect(resolution.merchantToUpsert?.aliases == ["Totally New Shop 12"])
    }
}

@Suite("MerchantPipelineIntegration")
struct MerchantPipelineIntegrationTests {
    @Test("Import setzt merchantID und kanonische Namen; Re-Import dupliziert Merchant nicht")
    func pipelineAssignsMerchants() async throws {
        let dependencies = try AppDependencies.inMemory()
        let pipeline = ImportPipeline(
            providers: dependencies.importProviders,
            transactionRepository: dependencies.transactionRepository,
            ruleRepository: dependencies.ruleRepository,
            importBatchRepository: dependencies.importBatchRepository,
            merchantRepository: dependencies.merchantRepository
        )
        let accountID = UUID()
        let fileData = try fixtureData("fixture_card_cashback")

        _ = try await pipeline.run(ImportFile(fileName: nil, data: fileData), into: accountID)
        _ = try await pipeline.run(ImportFile(fileName: nil, data: fileData), into: accountID)

        let merchants = try await dependencies.merchantRepository.merchants()
        let mcdonalds = try #require(merchants.first { $0.displayName == "McDonald's" })

        let stored = try await dependencies.transactionRepository.transactions(matching: TransactionQuery())
        let mcdonaldsTxns = stored.filter { $0.merchantID == mcdonalds.id }
        #expect(mcdonaldsTxns.count == 1)
        #expect(mcdonaldsTxns.allSatisfy { $0.merchantDisplayName == "McDonald's" })
        #expect(stored.allSatisfy { $0.merchantID != nil })
    }
}
