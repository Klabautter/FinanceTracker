import Foundation

struct DemoDataSet: Sendable {
    let accounts: [Account]
    let categories: [Category]
    let merchants: [Merchant]
    let transactions: [Transaction]
    var commitments: [RecurringCommitment] = []
    var budgets: [Budget] = []
    var transactionCollections: [TransactionCollection] = []
    var importBatches: [ImportBatch] = []
}

struct SeededRandom: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(nextUInt64() % UInt64(range.count))
    }

    mutating func double(in range: ClosedRange<Double>) -> Double {
        let fraction = Double(nextUInt64() % 1_000_000) / 1_000_000
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }

    mutating func decimal(in range: ClosedRange<Double>, scale: Int = 2) -> Decimal {
        let value = double(in: range)
        let multiplier = pow(10.0, Double(scale))
        let rounded = (value * multiplier).rounded() / multiplier
        return Decimal(string: String(format: "%.\(scale)f", rounded)) ?? 0
    }
}

enum DemoDataFactory {
    static func make(now: Date = Date()) -> DemoDataSet {
        let calendar = Calendar.current
        var rng = SeededRandom(seed: 0x46494E4345545241)

        let categories = Category.defaultCatalog()

        let giroAccount = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            name: String(localized: "Girokonto"),
            type: .checking,
            currency: .eur,
            maskedIdentifier: "•••• 4821",
            ibanLast4: "4821",
            source: .demo,
            // Stand laut Bankabruf von heute.
            reportedBalance: ReportedBalance(
                amount: Money(amount: Decimal(string: "3842.17")!, currency: .eur),
                asOf: now.addingTimeInterval(-2 * 3600),
                source: .bank
            )
        )
        let visaCard = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!,
            name: String(localized: "Visa Kreditkarte"),
            type: .creditCard,
            currency: .eur,
            maskedIdentifier: "•••• 1207",
            source: .demo,
            // Älterer Kontoauszug mit Saldo: offene Kartenschuld, Hinweis
            // „Ältester Stand vom …".
            reportedBalance: ReportedBalance(
                amount: Money(amount: Decimal(string: "-412.30")!, currency: .eur),
                asOf: calendar.date(byAdding: .day, value: -12, to: calendar.startOfDay(for: now))!,
                source: .file
            )
        )
        let mastercard = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000003")!,
            name: "Mastercard",
            type: .creditCard,
            currency: .eur,
            maskedIdentifier: "•••• 8341",
            source: .demo
        )
        // Bargeld mit Anfangsbestand: zeigt den echten Kontostand („Stand")
        // statt nur der Netto-Bewegung (Previews/Galerie).
        let wallet = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000005")!,
            name: String(localized: "Geldbeutel"),
            type: .cash,
            currency: .eur,
            source: .demo,
            openingBalance: 150,
            openingBalanceDate: calendar.date(byAdding: .day, value: -20, to: calendar.startOfDay(for: now))
        )
        // Fremdwährung mit Bankstand und ohne Buchungen: wird zum
        // Referenzkurs in den Gesamtstand umgerechnet. Die Mastercard hat
        // keinen Stand und erscheint als „Ohne bekannten Stand".
        let travelSavings = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000006")!,
            name: String(localized: "Reisekasse USD"),
            type: .savings,
            currency: .usd,
            maskedIdentifier: "•••• 5530",
            source: .demo,
            reportedBalance: ReportedBalance(
                amount: Money(amount: 1250, currency: .usd),
                asOf: now.addingTimeInterval(-26 * 3600),
                source: .bank
            )
        )
        // Per Datei-Import angelegt: lässt sich wie ein manuelles Konto
        // löschen („Konto und Transaktionen löschen?") und trägt den
        // Import-Verlauf mit fehlgeschlagenen Zeilen.
        let importedSavings = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000007")!,
            name: String(localized: "Tagesgeld"),
            type: .savings,
            currency: .eur,
            maskedIdentifier: "•••• 7702",
            source: .csvImport,
            openingBalance: 2000,
            openingBalanceDate: calendar.date(byAdding: .day, value: -60, to: calendar.startOfDay(for: now))
        )
        // Nach „Verbindung trennen" deaktiviert: erscheint unter „Getrennte
        // Konten" mit eigenem Löschen-Button. Bewusst ohne aktive
        // Verbindung: Jede Verbindung läuft über Enable Banking, ein
        // Aktualisieren in der Demo würde echte Zugangsdaten lesen.
        let formerAccount = Account(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000008")!,
            name: String(localized: "Altes Girokonto"),
            type: .checking,
            currency: .eur,
            maskedIdentifier: "•••• 3390",
            source: .openBanking,
            isActive: false
        )
        let accounts = [giroAccount, visaCard, mastercard, wallet, travelSavings, importedSavings, formerAccount]

        func merchant(_ name: String, aliases: [String] = []) -> Merchant {
            Merchant(displayName: name, aliases: aliases)
        }

        let merchants = [
            merchant("REWE", aliases: ["REWE SAGT DANKE"]),
            merchant("BILLA"),
            merchant("SPAR"),
            merchant("LIDL"),
            merchant("HOFER"),
            merchant("Amazon", aliases: ["AMZN MKTP DE", "AMAZON.ES"]),
            merchant("SPOTIFY"),
            merchant("NETFLIX"),
            merchant("SHELL"),
            merchant("Wiener Linien"),
            merchant("Apple", aliases: ["APPLE.COM/BILL"]),
            merchant("dm"),
            merchant("McDonald's"),
            merchant("Uber"),
            merchant("Zalando"),
            merchant("Acme GmbH", aliases: ["GEHALT ACME GMBH"]),
            merchant("Vermieter Musterstraße")
        ]

        let grocers = [("REWE", Category.groceries.id), ("BILLA", Category.groceries.id), ("SPAR", Category.groceries.id), ("LIDL", Category.groceries.id), ("HOFER", Category.groceries.id)]
        let restaurantNames = ["Mcdonald's", "Pizzeria Roma", "Kebap Haus", "Café Central"]

        var transactions: [Transaction] = []
        var externalCounter = 0

        func append(
            account: Account,
            rawMerchant: String,
            displayName: String,
            categoryID: UUID?,
            amount: Decimal,
            day: Date,
            paymentMethod: PaymentMethod?,
            kind: TransactionKind = .purchase,
            currency: CurrencyCode = .eur,
            cryptoAsset: String? = nil,
            cryptoAmount: Decimal? = nil,
            cashbackAmount: Decimal? = nil,
            status: TransactionStatus = .booked,
            source: TransactionSource = .demo
        ) {
            externalCounter += 1
            var bookingDate: Date?
            var authorizedDate: Date?
            if status == .booked {
                bookingDate = day
            } else {
                authorizedDate = day
            }
            let txn = Transaction(
                accountID: account.id,
                source: source,
                externalID: "demo-\(externalCounter)",
                sourceFingerprint: TransactionFingerprinter.fingerprint(
                    source: source,
                    accountID: account.id,
                    bookingDate: bookingDate ?? authorizedDate,
                    amount: Money(amount: amount, currency: currency),
                    merchantOrDescription: rawMerchant
                ),
                status: status,
                kind: kind,
                amount: Money(amount: amount, currency: currency),
                bookedAt: bookingDate,
                authorizedAt: authorizedDate,
                rawDescription: "\(rawMerchant) \(rng.int(in: 100_000...999_999))",
                rawMerchantName: rawMerchant,
                merchantDisplayName: displayName,
                categoryID: categoryID,
                paymentMethod: paymentMethod,
                cryptoAsset: cryptoAsset,
                cryptoAmount: cryptoAmount,
                cashbackAmount: cashbackAmount,
                cashbackCurrency: cashbackAmount != nil ? .eur : nil
            )
            transactions.append(txn)
        }

        // Barzahlungen der letzten drei Wochen (deterministisch, ohne den
        // seeded RNG zu verschieben): Stand = 150 − 41,10 = 108,90 €.
        let cashPurchases: [(daysAgo: Int, merchant: String, display: String, category: UUID, amount: String)] = [
            (18, "BAECKEREI MUELLER", String(localized: "Bäckerei Müller"), Category.groceries.id, "4.80"),
            (15, "KIOSK AM PLATZ", String(localized: "Kiosk am Platz"), Category.groceries.id, "6.50"),
            (11, "WOCHENMARKT STAND 12", String(localized: "Wochenmarkt"), Category.groceries.id, "12.30"),
            (8, "BAECKEREI MUELLER", String(localized: "Bäckerei Müller"), Category.groceries.id, "3.90"),
            (5, "CAFE CENTRAL", "Café Central", Category.restaurants.id, "9.40"),
            (2, "KIOSK AM PLATZ", String(localized: "Kiosk am Platz"), Category.groceries.id, "4.20")
        ]
        for purchase in cashPurchases {
            append(
                account: wallet,
                rawMerchant: purchase.merchant,
                displayName: purchase.display,
                categoryID: purchase.category,
                amount: -Decimal(string: purchase.amount)!,
                day: calendar.date(byAdding: .day, value: -purchase.daysAgo, to: calendar.startOfDay(for: now))!,
                paymentMethod: .cash
            )
        }

        let startOfDay180 = calendar.date(byAdding: .day, value: -179, to: calendar.startOfDay(for: now))!

        for dayOffset in 0...179 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfDay180) else { continue }
            let weekday = calendar.component(.weekday, from: day)
            let dayOfMonth = calendar.component(.day, from: day)

            if day == calendar.startOfDay(for: now) {
                continue
            }

            if rng.double(in: 0...1) < 0.45 {
                let grocer = grocers[rng.int(in: 0...(grocers.count - 1))]
                let amount = rng.decimal(in: 12...68)
                let useMastercard = rng.double(in: 0...1) < 0.18
                let account = useMastercard ? mastercard : (rng.double(in: 0...1) < 0.6 ? giroAccount : visaCard)
                append(
                    account: account,
                    rawMerchant: "\(grocer.0.uppercased()) \(rng.int(in: 1000...9999)) FILIALE",
                    displayName: grocer.0,
                    categoryID: grocer.1,
                    amount: -amount,
                    day: day,
                    paymentMethod: .cardPresent,
                    cashbackAmount: useMastercard ? (amount * Decimal(string: "0.01")!).roundedToCents() : nil,
                    status: dayOffset > 176 ? .pending : .booked
                )
            }

            if rng.double(in: 0...1) < 0.16 {
                let name = restaurantNames[rng.int(in: 0...(restaurantNames.count - 1))]
                let useMastercard = rng.double(in: 0...1) < 0.25
                let amount = rng.decimal(in: 9...48)
                append(
                    account: useMastercard ? mastercard : visaCard,
                    rawMerchant: name.uppercased(),
                    displayName: name,
                    categoryID: Category.restaurants.id,
                    amount: -amount,
                    day: day,
                    paymentMethod: .cardPresent,
                    status: dayOffset > 177 ? .pending : .booked
                )
            }

            if dayOffset % 9 == 3 {
                append(
                    account: giroAccount,
                    rawMerchant: "SHELL \(rng.int(in: 100...999))",
                    displayName: "SHELL",
                    categoryID: Category.fuel.id,
                    amount: -rng.decimal(in: 42...78),
                    day: day,
                    paymentMethod: .cardPresent
                )
            }

            if dayOfMonth == 1 {
                append(
                    account: giroAccount,
                    rawMerchant: "WIENER LINIEN JAHRESKARTE",
                    displayName: "Wiener Linien",
                    categoryID: Category.publicTransport.id,
                    amount: -Decimal(string: "33.90")!,
                    day: day,
                    paymentMethod: .directDebit
                )
                append(
                    account: giroAccount,
                    rawMerchant: "MIETE MUSTERSTRASSE 12",
                    displayName: String(localized: "Vermieter Musterstraße"),
                    categoryID: Category.rent.id,
                    amount: -Decimal(string: "985.00")!,
                    day: day,
                    paymentMethod: .standingOrder
                )
            }

            if dayOfMonth == 3 {
                append(
                    account: giroAccount,
                    rawMerchant: "SPOTIFY AB STOCKHOLM",
                    displayName: "SPOTIFY",
                    categoryID: Category.subscriptions.id,
                    amount: -Decimal(string: "10.99")!,
                    day: day,
                    paymentMethod: .directDebit
                )
            }

            if dayOfMonth == 14 {
                append(
                    account: giroAccount,
                    rawMerchant: "NETFLIX.COM",
                    displayName: "NETFLIX",
                    categoryID: Category.subscriptions.id,
                    amount: -Decimal(string: "13.99")!,
                    day: day,
                    paymentMethod: .cardOnline
                )
            }

            if dayOfMonth == 7 {
                append(
                    account: visaCard,
                    rawMerchant: "APPLE.COM/BILL ITUNES.COM",
                    displayName: "Apple",
                    categoryID: Category.subscriptions.id,
                    amount: -Decimal(string: "2.99")!,
                    day: day,
                    paymentMethod: .cardOnline
                )
            }

            if rng.double(in: 0...1) < 0.06 {
                let amount = rng.decimal(in: 11...95)
                append(
                    account: visaCard,
                    rawMerchant: "AMZN MKTP DE*\(rng.int(in: 10...99))AB\(rng.int(in: 100...999))",
                    displayName: "Amazon",
                    categoryID: Category.shopping.id,
                    amount: -amount,
                    day: day,
                    paymentMethod: .cardOnline
                )
            }

            if weekday == 6 && rng.double(in: 0...1) < 0.35 {
                append(
                    account: mastercard,
                    rawMerchant: "UBER TRIP HELPER",
                    displayName: "Uber",
                    categoryID: Category.taxi.id,
                    amount: -rng.decimal(in: 8...29),
                    day: day,
                    paymentMethod: .cardOnline
                )
            }

            if rng.double(in: 0...1) < 0.03 {
                append(
                    account: giroAccount,
                    rawMerchant: "DM DROGERIE MARKT \(rng.int(in: 100...999))",
                    displayName: "dm",
                    categoryID: Category.health.id,
                    amount: -rng.decimal(in: 5...40),
                    day: day,
                    paymentMethod: .cardPresent
                )
            }

            if dayOfMonth == 1 {
                append(
                    account: giroAccount,
                    rawMerchant: "GEHALT ACME GMBH",
                    displayName: "Acme GmbH",
                    categoryID: Category.income.id,
                    amount: Decimal(string: "2850.00")!,
                    day: day,
                    paymentMethod: .bankTransfer,
                    kind: .income
                )
            }
        }

        // Feste Buchung von heute, vorgemerkt: Der laufende Monat hat auch
        // am Monatsersten Ausgaben, und es gibt immer einen vorgemerkten
        // Umsatz (die zufälligen hängen vom Datum ab).
        append(
            account: giroAccount,
            rawMerchant: "REWE \(rng.int(in: 1000...9999)) FILIALE",
            displayName: "REWE",
            categoryID: Category.groceries.id,
            amount: -Decimal(string: "23.40")!,
            day: calendar.startOfDay(for: now),
            paymentMethod: .cardPresent,
            status: .pending
        )

        // Bewusst prüfwürdige Buchungen für Review Queue & Fremdwährungshinweis
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: calendar.startOfDay(for: now))!
        let twoDaysAgo = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now))!

        append(
            account: giroAccount,
            rawMerchant: "UNBEKANNTER HANDEL \(rng.int(in: 1000...9999))",
            displayName: String(localized: "Unbekannter Händler"),
            categoryID: nil,
            amount: -Decimal(string: "42.50")!,
            day: threeDaysAgo,
            paymentMethod: .cardPresent
        )

        append(
            account: visaCard,
            rawMerchant: "STARBUCKS STORE US \(rng.int(in: 1000...9999))",
            displayName: "Starbucks",
            categoryID: Category.restaurants.id,
            amount: -Decimal(string: "6.85")!,
            day: twoDaysAgo,
            paymentMethod: .cardOnline,
            currency: .usd
        )

        // Ab hier nur am Ende anhängen: Die Rohtexte ziehen Zufallszahlen,
        // davor eingefügte Buchungen würden alle späteren verschieben.
        func daysAgo(_ days: Int) -> Date {
            calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))!
        }

        // Erstattung und USD-Kauf beim selben Top-Händler: Kategorie- und
        // Händler-Drilldown zeigen beide Fälle (Erstattung positiv, Kauf
        // negativ, Fremdwährung mit Originalbetrag).
        append(
            account: visaCard,
            rawMerchant: "AMAZON.DE RUECKERSTATTUNG",
            displayName: "Amazon",
            categoryID: Category.shopping.id,
            amount: Decimal(string: "35.15")!,
            day: daysAgo(4),
            paymentMethod: .cardOnline,
            kind: .refund
        )
        append(
            account: visaCard,
            rawMerchant: "AMAZON.COM US",
            displayName: "Amazon",
            categoryID: Category.shopping.id,
            amount: -Decimal(string: "24.99")!,
            day: daysAgo(6),
            paymentMethod: .cardOnline,
            currency: .usd
        )

        // Ohne Kategorie, aber mit Händlern aus dem Verlauf: Die Prüfliste
        // schlägt die Kategorie der früheren Käufe vor („Vorschlag
        // übernehmen", „Alle Vorschläge übernehmen"). Nur Händler, die keine
        // System- oder Branchenwort-Regel trifft: Sonst kategorisiert die
        // App sie beim Laden selbst. „Unbekannter Händler" bleibt ohne.
        for (days, amount) in [(45, "24.00"), (17, "31.50")] {
            append(
                account: visaCard,
                rawMerchant: "STUDIO LINDNER",
                displayName: "Studio Lindner",
                categoryID: Category.leisure.id,
                amount: -Decimal(string: amount)!,
                day: daysAgo(days),
                paymentMethod: .cardPresent
            )
        }
        append(
            account: visaCard,
            rawMerchant: "STUDIO LINDNER",
            displayName: "Studio Lindner",
            categoryID: nil,
            amount: -Decimal(string: "27.00")!,
            day: daysAgo(1),
            paymentMethod: .cardPresent
        )
        append(
            account: giroAccount,
            rawMerchant: "KIOSK AM PLATZ",
            displayName: String(localized: "Kiosk am Platz"),
            categoryID: nil,
            amount: -Decimal(string: "5.60")!,
            day: daysAgo(4),
            paymentMethod: .cardPresent
        )

        // Per Datei importierte Zinsen aufs Tagesgeld (Import-Verlauf unten).
        let demoImportBatchID = UUID(uuidString: "80000000-0000-0000-0000-000000000001")!
        var importedIDs: [UUID] = []
        for (days, amount) in [(31, "3.12"), (1, "2.87")] {
            append(
                account: importedSavings,
                rawMerchant: "ZINSGUTSCHRIFT",
                displayName: String(localized: "Zinsen"),
                categoryID: Category.income.id,
                amount: Decimal(string: amount)!,
                day: daysAgo(days),
                paymentMethod: .bankTransfer,
                kind: .income,
                source: .genericCSV
            )
            transactions[transactions.count - 1].importBatchID = demoImportBatchID
            importedIDs.append(transactions[transactions.count - 1].id)
        }

        // Ältere Buchungen des getrennten Kontos.
        for (days, amount) in [(82, "27.45"), (75, "19.80")] {
            append(
                account: formerAccount,
                rawMerchant: "BILLA \(rng.int(in: 1000...9999)) FILIALE",
                displayName: "BILLA",
                categoryID: Category.groceries.id,
                amount: -Decimal(string: amount)!,
                day: daysAgo(days),
                paymentMethod: .cardPresent,
                source: .openBanking
            )
        }

        // Datei-Import mit Duplikat und zwei fehlgeschlagenen Zeilen:
        // „Letzte Imports" und „Fehlgeschlagene Zeilen anzeigen".
        let importCompletedAt = now.addingTimeInterval(-26 * 3600)
        let demoImportBatches = [
            ImportBatch(
                id: demoImportBatchID,
                providerIdentifier: "generic_csv",
                sourceRaw: TransactionSource.genericCSV.rawValue,
                fileName: "tagesgeld-umsaetze.csv",
                fileHashSHA256: ImportBatch.fileHash(of: Data("demo-tagesgeld".utf8)),
                startedAt: importCompletedAt.addingTimeInterval(-4),
                completedAt: importCompletedAt,
                totalRows: 5,
                importedCount: importedIDs.count,
                updatedCount: 0,
                duplicateCount: 1,
                failedCount: 2,
                mutations: importedIDs.map { ImportMutation(transactionID: $0, kind: .inserted, previousSnapshot: nil) },
                rowIssues: [
                    ImportBatchRowIssue(rowIndex: 3, reason: String(localized: "Betrag konnte nicht erkannt werden")),
                    ImportBatchRowIssue(rowIndex: 5, reason: String(localized: "Datum konnte nicht erkannt werden"))
                ]
            )
        ]

        // Demo-Fixkosten: Miete + Gehalt (Income), zeigt Fixkosten &
        // Abos und aktiviert den Forecast-Hero (Roadmap #112/#117/#126).
        // WP7: Die geplanten Termine (nextExpectedDate) machen die
        // Commitments für den occurrences-basierten Forecast planbar:
        // Miete und Gehalt jeweils am 1.
        let calendar2 = Calendar(identifier: .gregorian)
        let monthStart = calendar2.date(from: calendar2.dateComponents([.year, .month], from: now)) ?? now
        let rentDue = calendar2.date(byAdding: .day, value: 0, to: monthStart) ?? now
        let salaryDue = calendar2.date(byAdding: .month, value: 1, to: monthStart) ?? now
        // Gleiche Händler-Kennung wie die Erkennung (Konto + normalisierter
        // Anzeigename): Sonst erschiene ein bestätigter Zahlungsplan
        // zusätzlich als Vorschlag.
        func recurringKey(_ displayName: String, account: Account) -> String {
            let canonical = MerchantNormalizer().canonicalDisplayName(from: displayName) ?? displayName
            return RecurringMerchantIdentity(
                accountID: account.id,
                merchantKey: CategoryRuleEngine.normalizedKey(canonical)
            ).persistedKey
        }
        let demoCommitments = [
            RecurringCommitment(
                name: String(localized: "Miete"),
                merchantKey: recurringKey(String(localized: "Vermieter Musterstraße"), account: giroAccount),
                direction: .expense,
                cadence: .monthly,
                amountPolicy: .fixed,
                expectedAmount: Decimal(string: "985.00")!,
                currency: .eur,
                categoryID: Category.rent.id,
                nextExpectedDate: rentDue,
                status: .active,
                origin: .manual
            ),
            RecurringCommitment(
                name: String(localized: "Gehalt Acme GmbH"),
                merchantKey: recurringKey("Acme GmbH", account: giroAccount),
                direction: .income,
                cadence: .monthly,
                amountPolicy: .fixed,
                expectedAmount: Decimal(string: "2850.00")!,
                currency: .eur,
                nextExpectedDate: salaryDue,
                status: .active,
                origin: .manual,
                createdAt: now
            )
        ]

        // Demo-Budgets (Roadmap #102): machen Forecast-Hero + Budgets demo-fähig
        let demoBudgets = [
            Budget(
                name: String(localized: "Lebensmittel"),
                systemIconName: "cart",
                amount: Decimal(string: "500.00")!,
                currency: .eur,
                categoryIDs: [Category.groceries.id]
            ),
            Budget(
                name: "Shopping",
                systemIconName: "bag",
                amount: Decimal(string: "150.00")!,
                currency: .eur,
                categoryIDs: [Category.shopping.id]
            )
        ]

        let startOfToday = calendar.startOfDay(for: now)
        let demoPockets: [TransactionCollection]
        do {
            demoPockets = [
                try TransactionCollection(
                    id: UUID(uuidString: "70000000-0000-0000-0000-000000000001")!,
                    name: String(localized: "Sommer in Wien"),
                    systemIconName: "tram",
                    startDate: calendar.date(byAdding: .day, value: -21, to: startOfToday)!,
                    endDateExclusive: calendar.date(byAdding: .day, value: 8, to: startOfToday)!,
                    accountIDs: [giroAccount.id, visaCard.id],
                    createdAt: now,
                    updatedAt: now
                ),
                try TransactionCollection(
                    id: UUID(uuidString: "70000000-0000-0000-0000-000000000002")!,
                    name: String(localized: "Herbsturlaub"),
                    systemIconName: "airplane",
                    startDate: calendar.date(byAdding: .day, value: 14, to: startOfToday)!,
                    endDateExclusive: calendar.date(byAdding: .day, value: 22, to: startOfToday)!,
                    accountIDs: [visaCard.id],
                    createdAt: now,
                    updatedAt: now
                ),
                try TransactionCollection(
                    id: UUID(uuidString: "70000000-0000-0000-0000-000000000003")!,
                    name: String(localized: "Frühlingsausflug"),
                    systemIconName: "leaf",
                    startDate: calendar.date(byAdding: .day, value: -90, to: startOfToday)!,
                    endDateExclusive: calendar.date(byAdding: .day, value: -59, to: startOfToday)!,
                    accountIDs: [mastercard.id],
                    createdAt: now,
                    updatedAt: now
                )
            ]
        } catch {
            preconditionFailure("Invalid deterministic demo pocket: \(error)")
        }

        return DemoDataSet(
            accounts: accounts,
            categories: categories,
            merchants: merchants,
            transactions: transactions,
            commitments: demoCommitments,
            budgets: demoBudgets,
            transactionCollections: demoPockets,
            importBatches: demoImportBatches
        )
    }
}

private extension Decimal {
    func roundedToCents() -> Decimal { roundedToCentsInternal(scale: 2) }

    private func roundedToCentsInternal(scale: Int) -> Decimal {
        let handler = NSDecimalNumberHandler(
            roundingMode: .plain,
            scale: Int16(clamping: scale),
            raiseOnExactness: false,
            raiseOnOverflow: false,
            raiseOnUnderflow: false,
            raiseOnDivideByZero: false
        )
        return NSDecimalNumber(decimal: self).rounding(accordingToBehavior: handler).decimalValue
    }
}
