import Foundation

struct TransactionPage: Sendable, Equatable {
    let transactions: [Transaction]
    let hasMore: Bool
}

enum TransactionMergeError: Error, Equatable {
    /// Eine entfernte Buchung verweist auf keine der behaltenen.
    case missingKeptTransaction
}

/// Ergebnis von `assignCategoriesToUncategorized`.
struct CategoryAssignmentResult: Equatable, Sendable {
    var assignedIDs: Set<Transaction.ID> = []
    /// Buchungen ohne Kategorie, zu denen keine Regel passt.
    var unmatchedCount = 0
}

protocol TransactionRepository: Sendable {
    func transactionPage(
        matching query: TransactionQuery,
        sort: TransactionSortOrder,
        offset: Int,
        limit: Int
    ) async throws -> TransactionPage
    func transactions(matching query: TransactionQuery) async throws -> [Transaction]
    func transactions(accountID: UUID, source: TransactionSource) async throws -> [Transaction]
    func recentTransactions(limit: Int) async throws -> [Transaction]
    func transaction(id: UUID) async throws -> Transaction?
    func upsert(_ transactions: [Transaction]) async throws
    /// Speichert Buchungen und Annotationen gemeinsam, ganz oder gar nicht.
    func save(_ transactions: [Transaction], annotations: [TransactionAnnotation]) async throws
    /// Führt doppelte Buchungen in einem Schreibvorgang zusammen, ganz oder
    /// gar nicht: speichert die behaltenen Buchungen, hängt alles vom Nutzer
    /// Angelegte (Annotation, Splits, Anteile, Belege, Sammlungs-Overrides,
    /// Zahlungszuordnungen) um, wo die behaltene Buchung nichts Eigenes hat,
    /// und löscht die übrigen.
    /// - Parameter removing: entfernte ID → ID einer Buchung aus `kept`.
    func mergeTransactions(into kept: [Transaction], removing: [Transaction.ID: Transaction.ID]) async throws
    /// Entfernt einzelne Buchungen samt abhängiger Zeilen (atomar).
    func deleteTransactions(ids: Set<UUID>) async throws
    /// Die Buchungen mit allem, was `deleteTransactions` mit ihnen entfernt.
    func bundle(ids: Set<UUID>) async throws -> TransactionBundle
    /// Holt gelöschte Buchungen vollständig zurück, außer ihr Konto ist
    /// inzwischen gelöscht. Liefert die IDs, die es danach gibt.
    func restore(_ bundle: TransactionBundle) async throws -> Set<Transaction.ID>
    func count() async throws -> Int

    /// Leichte Review-Projection (globale Kandidaten
    /// ohne Full-Domain-Hydration).
    func reviewCandidateTransactions() async throws -> [Transaction]

    /// Dieselbe leichte Projection in Scheiben, jede Buchung genau einmal.
    /// Für Auswertungen über den ganzen Bestand (Kontostände, Prüfzahl),
    /// die Scheibe für Scheibe zusammenzählen, statt alle Buchungen
    /// gleichzeitig im Speicher zu halten.
    func lightTransactionSlices() -> AsyncThrowingStream<[Transaction], Error>

    /// MacUX-Automatisierung (System-Katalog-Rückfill): Batch-Ladung nach
    /// IDs.
    func transactions(ids: Set<UUID>) async throws -> [Transaction]

    /// Wendet eine bestätigte Lernregel ausschließlich auf bislang
    /// unkategorisierte Bestandsbuchungen an.
    func assignCategoriesToUncategorized(
        matching rules: [CategoryRule],
        assignableCategoryIDs: Set<Category.ID>
    ) async throws -> CategoryAssignmentResult

    /// Schlanke Bewegungszeilen für Kontostände. Unlesbarer Betrag oder
    /// Status wirft; andere Felder liest der Kontostand nicht.
    func accountMovementRows() async throws -> [AccountMovementRow]

    /// Entfernt Zeilen, deren Buchung nicht mehr existiert (Annotationen,
    /// Splits, Zuordnungen, Belege …). Liefert die Anzahl entfernter Zeilen.
    func purgeOrphanedDependents() async throws -> Int

    /// Bestand eines Kontos, gegen den ein Bankabruf abgeglichen wird, ohne
    /// das ganze Konto zu laden (Roadmap 3.3): alle Buchungen im
    /// Datumsfenster, dazu unabhängig vom Datum jene mit einer der
    /// gemeldeten Bank-IDs und jene in einem der genannten Zustände
    /// (offene Vormerkungen). Jede Buchung höchstens einmal, älteste zuerst.
    func reconciliationCandidates(
        accountID: UUID,
        window: DateInterval?,
        externalIDs: Set<String>,
        statuses: Set<TransactionStatus>
    ) async throws -> [Transaction]

    /// Buchungen eines Kontos und einer Quelle, die noch keine Kategorie
    /// haben oder eine der genannten tragen. Für das nachträgliche Einordnen
    /// von Umbuchungen nach einem Bankabruf, ohne das Konto zu laden.
    func transactions(
        accountID: UUID,
        source: TransactionSource,
        uncategorizedOrIn categoryIDs: Set<Category.ID>
    ) async throws -> [Transaction]

    /// Nutzer-Annotationen (Art-Korrektur, Ausschluss …) der genannten
    /// Buchungen. Automatiken, die Buchungen umschreiben (z. B.
    /// `LinkOwnTransfers`), lesen darüber die Nutzerentscheidungen, damit
    /// diese Vorrang vor System-Heuristiken haben (Regeln 22/27).
    func userAnnotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation]
}

protocol TransactionAnnotationRepository: Sendable {
    func annotations(transactionIDs: Set<UUID>) async throws -> [TransactionAnnotation]
    func annotation(transactionID: UUID) async throws -> TransactionAnnotation?
    func upsert(_ annotations: [TransactionAnnotation]) async throws
    func delete(transactionID: UUID) async throws
}

protocol TransactionCollectionRepository: Sendable {
    func collections() async throws -> [TransactionCollection]
    func collection(id: UUID) async throws -> TransactionCollection?
    func upsert(_ collections: [TransactionCollection]) async throws
    /// Löscht zuerst alle Overrides der Collection.
    func delete(id: UUID) async throws
}

protocol TransactionCollectionOverrideRepository: Sendable {
    func overrides(collectionID: UUID) async throws -> [TransactionCollectionOverride]
    func allOverrides() async throws -> [TransactionCollectionOverride]
    func upsert(_ overrides: [TransactionCollectionOverride]) async throws
    func delete(collectionID: UUID, transactionID: UUID) async throws
}

extension TransactionAnnotationRepository {
    /// Alle Annotationen (z. B. für Tag-Usage-Zählungen).
    func annotations() async throws -> [TransactionAnnotation] {
        try await annotations(transactionIDs: [])
    }

    /// Die Buchungen mit ihren Nutzer-Annotationen verrechnet.
    func applyingAnnotations(to transactions: [Transaction]) async throws -> [Transaction] {
        guard !transactions.isEmpty else { return [] }
        return EffectiveTransactionResolver().applying(
            annotations: try await annotations(transactionIDs: Set(transactions.map(\.id))),
            to: transactions
        )
    }
}

protocol TransactionSplitRepository: Sendable {
    func allSplitLines() async throws -> [TransactionSplitLine]
    func splitLines(parentTransactionID: UUID) async throws -> [TransactionSplitLine]
    func splitLines(parentTransactionIDs: Set<UUID>) async throws -> [TransactionSplitLine]
    func replaceAll(parentTransactionID: UUID, with lines: [TransactionSplitLine]) async throws
    func deleteAll(parentTransactionID: UUID) async throws
}

/// Gespeicherte Gruppenanteile. Die Funktion dazu gibt es nicht mehr; die
/// Zeilen bleiben für Backup, Sync und den Wallet-Abgleich erhalten.
protocol SharedExpenseShareRepository: Sendable {
    func allShares() async throws -> [SharedExpenseShare]
    func shares(transactionID: UUID) async throws -> [SharedExpenseShare]
    func upsert(_ shares: [SharedExpenseShare]) async throws
    func delete(id: UUID) async throws
}

protocol RecurringCommitmentRepository: Sendable {
    func commitments() async throws -> [RecurringCommitment]
    func upsert(_ commitments: [RecurringCommitment]) async throws
    func delete(id: UUID) async throws

    func occurrences(commitmentID: UUID) async throws -> [RecurringOccurrence]
    func allOccurrences() async throws -> [RecurringOccurrence]
    /// Eine Zuordnung je Zahlungsplan und Buchung: Ein zweiter Aufruf für
    /// dasselbe Paar legt nichts doppelt an. Eine bekannte ID mit anderer
    /// Buchung hängt die Zuordnung um.
    func addOccurrence(_ occurrence: RecurringOccurrence) async throws
    func removeOccurrence(id: UUID) async throws
}

protocol TransactionAttachmentRepository: Sendable {
    func attachments(transactionID: UUID) async throws -> [TransactionAttachment]
    func allAttachments() async throws -> [TransactionAttachment]
    func add(_ attachment: TransactionAttachment) async throws
    func delete(id: UUID) async throws
}

protocol AccountRepository: Sendable {
    func accounts() async throws -> [Account]
    func account(id: UUID) async throws -> Account?
    func account(providerAccountID: String, connectionID: UUID) async throws -> Account?
    func upsert(_ accounts: [Account]) async throws

    /// Entfernt ein Konto zusammen mit allen seinen Buchungen (atomar).
    func deleteAccountWithTransactions(id: UUID) async throws

    /// Von Bank oder Datei gemeldeten Stand speichern; ein älterer ersetzt
    /// keinen neueren.
    func saveReportedBalance(_ balance: ReportedBalance, accountID: UUID) async throws
}

protocol CategoryRepository: Sendable {
    func categories() async throws -> [Category]
    func upsert(_ categories: [Category]) async throws

    func usageCounts() async throws -> [UUID: Int]

    /// Löscht eine Kategorie und hängt alle Verweise um: Buchungen,
    /// Splitzeilen, Fixkosten und Budgets (nil = „Ohne Kategorie“ bzw. aus
    /// dem Budget entfernt); Regeln mit ihr als Ziel entfallen. Roadmap #50.
    /// Fachliche Vorprüfung: `DeleteCategory`.
    func delete(id: UUID, reassignTo newCategoryID: UUID?) async throws
}

protocol MerchantRepository: Sendable {
    func merchants() async throws -> [Merchant]
    func upsert(_ merchants: [Merchant]) async throws
    /// Löscht den Händler nur, wenn auf diesem Gerät nichts mehr auf ihn
    /// verweist. Gibt `false` zurück, wenn er bleibt (noch referenziert oder
    /// nicht vorhanden); Verweise werden nie umgeschrieben.
    func deleteIfUnreferenced(id: UUID) async throws -> Bool
}

protocol CategoryRuleRepository: Sendable {
    func rules() async throws -> [CategoryRule]
    func upsert(_ rules: [CategoryRule]) async throws
    func delete(id: UUID) async throws
}

protocol ConnectionRepository: Sendable {
    func connections() async throws -> [Connection]
    func connection(id: UUID) async throws -> Connection?
    func upsert(_ connections: [Connection]) async throws
    func delete(id: UUID) async throws
    /// Trennt eine Verbindung atomar: Ihre Konten werden inaktiv und ohne
    /// Verbindung gespeichert und die Verbindung gelöscht, alles in einem
    /// Schreibvorgang (ganz oder gar nicht).
    func disconnect(id: UUID) async throws
}

protocol BudgetRepository: Sendable {
    func budgets() async throws -> [Budget]
    func upsert(_ budgets: [Budget]) async throws
    func delete(id: UUID) async throws

    func amountHistory(budgetID: UUID?) async throws -> [BudgetAmountHistory]
    func upsertAmountHistory(_ entry: BudgetAmountHistory) async throws
    /// Für den Sync: einen einzelnen Historieneintrag löschen.
    func deleteAmountHistory(id: UUID) async throws
    /// Für den Sync: einen empfangenen Historieneintrag geräteübergreifend
    /// deterministisch mit dem lokalen Eintrag derselben
    /// `(budgetID, periodStart)` zusammenführen.
    func mergeRemoteAmountHistory(_ entry: BudgetAmountHistory, remoteContentWins: Bool) async throws
}

protocol TagRepository: Sendable {
    func tags() async throws -> [Tag]
    func upsert(_ tags: [Tag]) async throws
    func delete(id: UUID) async throws
    func usageCounts() async throws -> [UUID: Int]
}

/// Schlanke Bewegungszeile für Kontostände.
/// Liegt in Domain, weil `TransactionRepository` sie liefert (Rule 14).
struct AccountMovementRow: Sendable {
    let accountID: UUID
    let amount: Money
    let status: TransactionStatus
    /// Anzeigedatum wie `Transaction.displayDate` (gebucht, sonst autorisiert,
    /// sonst Valuta, sonst angelegt), für den
    /// Kontostand ab Anfangsbestand-Stichtag.
    let date: Date
}

/// Protokoll der Kurzbefehl-Aufrufe und Kartenzuordnung, nur auf diesem Gerät.
protocol WalletCaptureStore: Sendable {
    /// Neueste zuerst.
    func entries() async throws -> [WalletCaptureEntry]
    /// Legt den Eintrag an oder ersetzt den mit derselben ID.
    func save(_ entry: WalletCaptureEntry) async throws
    func links() async throws -> [WalletCardLink]
    /// `nil` entfernt die Zuordnung.
    func setLink(cardTitle: String, accountID: UUID?) async throws
    func clearEntries() async throws
    func deleteAll() async throws
}
