import Foundation

struct Category: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    /// Name in Datenbank, Sync und Backup. Standardkategorien tragen hier
    /// auf jedem Gerät ihren deutschen Namen.
    private(set) var storedName: String
    var systemIconName: String
    var colorToken: CategoryColorToken
    var parentID: Category.ID?

    /// Name zum Anzeigen und Bearbeiten: Standardkategorien erscheinen in der
    /// Systemsprache, solange der Nutzer sie nicht umbenannt hat.
    var name: String {
        get {
            guard Self.defaultNamesByID[id] == storedName else { return storedName }
            return Self.localizedDefaultName(id: id) ?? storedName
        }
        set { storedName = Self.canonicalName(newValue, id: id) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, storedName = "name", systemIconName, colorToken, parentID
    }

    init(
        id: UUID = UUID(),
        name: String,
        systemIconName: String,
        colorToken: CategoryColorToken = .gray,
        parentID: Category.ID? = nil
    ) {
        self.init(
            id: id, storedName: Self.canonicalName(name, id: id),
            systemIconName: systemIconName, colorToken: colorToken, parentID: parentID
        )
    }

    /// Aus Datenbank, Sync und Backup: Der Name bleibt, wie er dort steht.
    init(id: UUID, storedName: String, systemIconName: String, colorToken: CategoryColorToken, parentID: Category.ID?) {
        self.id = id
        self.storedName = storedName
        self.systemIconName = systemIconName
        self.colorToken = colorToken
        self.parentID = parentID
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            storedName: try values.decode(String.self, forKey: .storedName),
            systemIconName: try values.decode(String.self, forKey: .systemIconName),
            colorToken: try values.decode(CategoryColorToken.self, forKey: .colorToken),
            parentID: try values.decodeIfPresent(Category.ID.self, forKey: .parentID)
        )
    }
}

extension Category {
    static let food = Category(
        id: UUID(uuidString: "00000001-0000-0000-0000-000000000000")!,
        name: "Essen & Trinken",
        systemIconName: "fork.knife",
        colorToken: .orange
    )
    static let groceries = Category(
        id: UUID(uuidString: "00000001-0000-0000-0000-000000000001")!,
        name: "Lebensmittel",
        systemIconName: "cart",
        colorToken: .green,
        parentID: Category.food.id
    )
    static let restaurants = Category(
        id: UUID(uuidString: "00000001-0000-0000-0000-000000000002")!,
        name: "Restaurants",
        systemIconName: "cup.and.saucer",
        colorToken: .orange,
        parentID: Category.food.id
    )
    static let mobility = Category(
        id: UUID(uuidString: "00000002-0000-0000-0000-000000000000")!,
        name: "Mobilität",
        systemIconName: "car",
        colorToken: .blue
    )
    static let fuel = Category(
        id: UUID(uuidString: "00000002-0000-0000-0000-000000000001")!,
        name: "Tanken",
        systemIconName: "fuelpump",
        colorToken: .red,
        parentID: Category.mobility.id
    )
    static let publicTransport = Category(
        id: UUID(uuidString: "00000002-0000-0000-0000-000000000002")!,
        name: "ÖPNV",
        systemIconName: "bus",
        colorToken: .teal,
        parentID: Category.mobility.id
    )
    static let taxi = Category(
        id: UUID(uuidString: "00000002-0000-0000-0000-000000000003")!,
        name: "Taxi",
        systemIconName: "car.side",
        colorToken: .indigo,
        parentID: Category.mobility.id
    )
    static let parkingAndTolls = Category(
        id: UUID(uuidString: "00000002-0000-0000-0000-000000000004")!,
        name: "Parken & Maut",
        systemIconName: "parkingsign.circle",
        colorToken: .blue,
        parentID: Category.mobility.id
    )
    static let shopping = Category(
        id: UUID(uuidString: "00000003-0000-0000-0000-000000000000")!,
        name: "Shopping",
        systemIconName: "bag",
        colorToken: .purple
    )
    static let subscriptions = Category(
        id: UUID(uuidString: "00000004-0000-0000-0000-000000000000")!,
        name: "Abos",
        systemIconName: "repeat",
        colorToken: .indigo
    )
    static let travel = Category(
        id: UUID(uuidString: "00000005-0000-0000-0000-000000000000")!,
        name: "Reisen",
        systemIconName: "airplane",
        colorToken: .teal
    )
    static let housing = Category(
        id: UUID(uuidString: "00000006-0000-0000-0000-000000000000")!,
        name: "Wohnen",
        systemIconName: "house",
        colorToken: .blue
    )
    static let rent = Category(
        id: UUID(uuidString: "00000006-0000-0000-0000-000000000001")!,
        name: "Miete",
        systemIconName: "key.horizontal",
        colorToken: .blue,
        parentID: Category.housing.id
    )
    static let utilities = Category(
        id: UUID(uuidString: "00000006-0000-0000-0000-000000000002")!,
        name: "Energie & Nebenkosten",
        systemIconName: "bolt.house",
        colorToken: .yellow,
        parentID: Category.housing.id
    )
    static let health = Category(
        id: UUID(uuidString: "00000007-0000-0000-0000-000000000000")!,
        name: "Gesundheit",
        systemIconName: "cross.case",
        colorToken: .red
    )
    static let income = Category(
        id: UUID(uuidString: "00000008-0000-0000-0000-000000000000")!,
        name: "Einkünfte",
        systemIconName: "plus.circle",
        colorToken: .green
    )
    static let transfers = Category(
        id: UUID(uuidString: "00000009-0000-0000-0000-000000000000")!,
        name: "Umbuchungen",
        systemIconName: "arrow.left.arrow.right",
        colorToken: .gray
    )
    static let cash = Category(
        id: UUID(uuidString: "0000000A-0000-0000-0000-000000000000")!,
        name: "Bargeld",
        systemIconName: "banknote",
        colorToken: .yellow
    )
    static let other = Category(
        id: UUID(uuidString: "0000000B-0000-0000-0000-000000000000")!,
        name: "Sonstiges",
        systemIconName: "ellipsis.circle",
        colorToken: .gray
    )

    /// Wertpapierkäufe, Sparpläne und -verkäufe: Geld, das ins Depot fließt
    /// oder von dort zurückkommt.
    static let investments = Category(
        id: UUID(uuidString: "0000000C-0000-0000-0000-000000000000")!,
        name: "Geldanlage",
        systemIconName: "chart.line.uptrend.xyaxis",
        colorToken: .indigo
    )
    static let leisure = Category(
        id: UUID(uuidString: "0000000D-0000-0000-0000-000000000000")!,
        name: "Freizeit",
        systemIconName: "ticket",
        colorToken: .purple
    )

    static func defaultCatalog() -> [Category] {
        [food, groceries, restaurants,
         mobility, fuel, publicTransport, taxi, parkingAndTolls,
         shopping, subscriptions, travel, leisure,
         housing, rent, utilities, health,
         income, transfers, cash, investments, other]
    }
}

extension Category {
    private static let defaultNamesByID: [UUID: String] = Dictionary(
        uniqueKeysWithValues: defaultCatalog().map { ($0.id, $0.storedName) }
    )

    /// Aus dem Editor eines englischen Geräts kommt der englische Anzeigename
    /// einer Standardkategorie und steht für ihren deutschen. Auf anderen
    /// Geräten ist er ein selbst gewählter Name.
    static func canonicalName(_ name: String, id: UUID, displaysEnglish: Bool = displaysEnglish) -> String {
        guard displaysEnglish, let names = englishDefaultNames[id.uuidString], names.english == name else { return name }
        return names.german
    }

    static let displaysEnglish = Bundle.main.preferredLocalizations.first?.hasPrefix("en") == true

    /// Literale statt `defaultCatalog()`, dessen Kategorien selbst über
    /// `canonicalName` entstehen. Ohne Namen, die in beiden Sprachen gleich sind.
    private static let englishDefaultNames: [String: (english: String, german: String)] = [
        "00000001-0000-0000-0000-000000000000": ("Food & Drink", "Essen & Trinken"),
        "00000001-0000-0000-0000-000000000001": ("Groceries", "Lebensmittel"),
        "00000002-0000-0000-0000-000000000000": ("Transportation", "Mobilität"),
        "00000002-0000-0000-0000-000000000001": ("Fuel", "Tanken"),
        "00000002-0000-0000-0000-000000000002": ("Public Transit", "ÖPNV"),
        "00000002-0000-0000-0000-000000000004": ("Parking & Tolls", "Parken & Maut"),
        "00000004-0000-0000-0000-000000000000": ("Subscriptions", "Abos"),
        "00000005-0000-0000-0000-000000000000": ("Travel", "Reisen"),
        "0000000D-0000-0000-0000-000000000000": ("Leisure", "Freizeit"),
        "00000006-0000-0000-0000-000000000000": ("Housing", "Wohnen"),
        "00000006-0000-0000-0000-000000000001": ("Rent", "Miete"),
        "00000006-0000-0000-0000-000000000002": ("Utilities", "Energie & Nebenkosten"),
        "00000007-0000-0000-0000-000000000000": ("Health", "Gesundheit"),
        "00000008-0000-0000-0000-000000000000": ("Income", "Einkünfte"),
        "00000009-0000-0000-0000-000000000000": ("Transfers", "Umbuchungen"),
        "0000000A-0000-0000-0000-000000000000": ("Cash", "Bargeld"),
        "0000000C-0000-0000-0000-000000000000": ("Investments", "Geldanlage"),
        "0000000B-0000-0000-0000-000000000000": ("Other", "Sonstiges")
    ]

    // Literale statt dynamischer Schlüssel, damit der Compiler sie für den
    // String-Katalog findet.
    private static func localizedDefaultName(id: UUID) -> String? {
        switch id {
        case food.id: String(localized: "Essen & Trinken")
        case groceries.id: String(localized: "Lebensmittel")
        case restaurants.id: String(localized: "Restaurants")
        case mobility.id: String(localized: "Mobilität")
        case fuel.id: String(localized: "Tanken")
        case publicTransport.id: String(localized: "ÖPNV")
        case taxi.id: String(localized: "Taxi")
        case parkingAndTolls.id: String(localized: "Parken & Maut")
        case shopping.id: String(localized: "Shopping")
        case subscriptions.id: String(localized: "Abos")
        case travel.id: String(localized: "Reisen")
        case leisure.id: String(localized: "Freizeit")
        case housing.id: String(localized: "Wohnen")
        case rent.id: String(localized: "Miete")
        case utilities.id: String(localized: "Energie & Nebenkosten")
        case health.id: String(localized: "Gesundheit")
        case income.id: String(localized: "Einkünfte")
        case transfers.id: String(localized: "Umbuchungen")
        case cash.id: String(localized: "Bargeld")
        case investments.id: String(localized: "Geldanlage")
        case other.id: String(localized: "Sonstiges")
        default: nil
        }
    }
}
