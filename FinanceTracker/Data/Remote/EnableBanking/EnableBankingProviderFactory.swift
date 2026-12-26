import Foundation

/// Enable Banking Provider-Wiring: liest Application ID + privaten
/// PEM-Schlüssel aus dem Keychain und liefert den Provider.
struct EnableBankingProviderFactory: BankProviderResolving {
    /// Redirect-URL, die im Control Panel für die Anwendung registriert ist.
    /// Für den Dev-Flow (Redirect-URL einfügen) fachlich beliebig, aber
    /// whitelist-konsistent.
    static let defaultRedirectURL = "https://enablebanking.com/redirect"
    /// Optionaler Rücksprung direkt in die App. Wird genutzt, wenn er in der
    /// Enable-Banking-Anwendung als Redirect-URL eingetragen ist; dann muss
    /// niemand die Adresse aus dem Browser kopieren.
    static let appRedirectURL = "financetracker://bank-callback"

    let redirectURL: String
    let credentialStore: any EnableBankingCredentialStoring
    /// Eine Instanz für die Laufzeit der App (gehört `AppDependencies`), damit
    /// alle Provider dieselben gemerkten Kontodetails nutzen.
    var accountDetailsCache = AccountDetailsCache()

    func makeBankDataProvider() -> any BankDataProvider {
        EnableBankingBankDataProvider(
            redirectURL: redirectURL,
            transport: URLSessionTransport(),
            accountDetailsCache: accountDetailsCache
        ) { [store = credentialStore] in
            guard let applicationID = store.readApplicationID(), !applicationID.isEmpty,
                  let privateKeyPEM = store.readPrivateKey(), !privateKeyPEM.isEmpty else {
                throw BankProviderError.missingCredentials
            }
            return EnableBankingCredentials(applicationID: applicationID, privateKeyPEM: privateKeyPEM)
        }
    }
}

protocol EnableBankingCredentialStoring: Sendable {
    func save(applicationID: String, privateKeyPEM: String) throws
    func readApplicationID() -> String?
    func readPrivateKey() -> String?
    /// Entfernt die Zugangsdaten von diesem Gerät. `onAllDevices` hält das
    /// Entfernen als Entscheidung fest, der die anderen Geräte beim nächsten
    /// `syncWithCloudKeychain()` folgen, bis wieder ein Schlüssel gespeichert wird.
    func remove(onAllDevices: Bool) throws
    /// Gleicht mit dem iCloud-Schlüsselbund ab: Die jüngere Entscheidung gilt,
    /// ob Schlüssel gespeichert oder Schlüssel entfernt.
    func syncWithCloudKeychain() throws
    /// Der Nutzer teilt den Schlüssel dieses Geräts ab jetzt. Das ist eine neue
    /// Entscheidung: Ein früheres Entfernen auf einem anderen Gerät nimmt ihn
    /// nicht mehr weg.
    func startSharingWithCloudKeychain() throws
    /// Entfernt die synchronisierte Kopie im iCloud-Schlüsselbund (lokale Kopie bleibt).
    func deleteCloudKeychainCopy()
}

extension EnableBankingCredentialStoring {
    func syncWithCloudKeychain() throws {}
    func startSharingWithCloudKeychain() throws {}
    func deleteCloudKeychainCopy() {}
}

/// Zugangsdaten im Schlüsselbund, pro App-Lauf einmal gelesen.
///
/// Ohne Apple-Team-ID merkt sich macOS die Schlüsselbund-Freigabe nur für
/// genau diesen Build. Jeder Lesezugriff kann deshalb eine Passwortabfrage
/// auslösen. Darum: ein einziger Eintrag für Application ID und Schlüssel
/// (eine Abfrage statt zwei), einmal gelesen und im Arbeitsspeicher
/// gehalten. Eine Instanz pro App (AppDependencies).
final class KeychainEnableBankingCredentialStore: EnableBankingCredentialStoring, @unchecked Sendable {
    /// Letzte Entscheidung des Nutzers: Schlüssel gespeichert, oder ohne
    /// Schlüssel und mit Zeitpunkt: entfernt. Ältere App-Versionen lesen einen
    /// Entfernt-Vermerk als „kein Schlüssel" und speichern keinen Zeitpunkt.
    /// Auf diesem Gerät sagt dann der Schlüsselbund, seit wann der Eintrag gilt.
    /// In iCloud gilt ein Eintrag ohne Zeitpunkt als älter als jede datierte
    /// Entscheidung: Ältere Versionen schreiben dort auch alte Schlüssel neu.
    private struct Decision: Codable, Equatable {
        var applicationID: String?
        var privateKeyPEM: String?
        var decidedAt: Date?

        var hasKey: Bool { applicationID != nil && privateKeyPEM != nil }

        /// `nil` bei unlesbarem Inhalt.
        init?(json: String) {
            guard let decoded = try? JSONDecoder().decode(Decision.self, from: Data(json.utf8)),
                  decoded.hasKey || decoded.decidedAt != nil else { return nil }
            self = decoded
        }

        init(applicationID: String, privateKeyPEM: String, decidedAt: Date) {
            self.applicationID = applicationID
            self.privateKeyPEM = privateKeyPEM
            self.decidedAt = decidedAt
        }

        init(removedAt date: Date) {
            decidedAt = date
        }

        func isNewer(than other: Decision) -> Bool {
            (decidedAt ?? .distantPast) > (other.decidedAt ?? .distantPast)
        }
    }

    private static let combinedAccount = "credentials"

    private let keychain: any KeychainStoring
    private let cloudKeychain: any KeychainStoring
    /// Schützt auch die Zugriffe auf den Schlüsselbund: Ein Abgleich im
    /// Hintergrund darf einen gerade entfernten Schlüssel nicht zurückschreiben.
    private let lock = NSLock()

    /// Nur Tests geben andere Ablagen an.
    init(
        keychain: any KeychainStoring = KeychainStore.enableBanking,
        cloudKeychain: any KeychainStoring = KeychainStore.enableBankingSync
    ) {
        self.keychain = keychain
        self.cloudKeychain = cloudKeychain
    }
    private var cached: Decision?
    private var hasLoaded = false

    func save(applicationID: String, privateKeyPEM: String) throws {
        try lock.withLock {
            try storeLocally(Decision(
                applicationID: applicationID,
                privateKeyPEM: privateKeyPEM,
                decidedAt: nextDecisionDate()
            ))
        }
    }

    func readApplicationID() -> String? { lock.withLock { try? localDecision()?.applicationID } }
    func readPrivateKey() -> String? { lock.withLock { try? localDecision()?.privateKeyPEM } }

    func remove(onAllDevices: Bool) throws {
        try lock.withLock {
            guard onAllDevices else {
                deleteLocally()
                deleteCloudKey()
                return
            }
            let removal = Decision(removedAt: nextDecisionDate())
            do {
                try storeLocally(removal)
            } catch {
                // In iCloud genügt der Vermerk: Von dort kommt er zurück.
                try write(removal, to: cloudKeychain)
                return
            }
            do {
                try write(removal, to: cloudKeychain)
            } catch {
                // Der Vermerk liegt auf diesem Gerät; der nächste Abgleich trägt ihn nach.
                BankSyncService.logger.error("Entfernen des Bank-Schlüssels noch nicht in iCloud: \(String(reflecting: error), privacy: .private)")
            }
        }
    }

    func syncWithCloudKeychain() throws {
        try lock.withLock { try reconcileWithCloud() }
    }

    func startSharingWithCloudKeychain() throws {
        try lock.withLock {
            if let local = try localDecision(), local.hasKey, let cloud = try cloudDecision(), !cloud.hasKey {
                try share(local, insteadOf: cloud)
            }
            try reconcileWithCloud()
        }
    }

    func deleteCloudKeychainCopy() {
        lock.withLock { deleteCloudKey() }
    }

    // MARK: - Nur mit gehaltenem `lock`

    private func reconcileWithCloud() throws {
        let local = try localDecision()
        let cloud = try cloudDecision()
        guard local != cloud else { return }
        if var cloud, local.map(cloud.isNewer(than:)) ?? true {
            // Sonst gälte er hier ab jetzt, obwohl niemand ihn gerade geladen hat.
            cloud.decidedAt = cloud.decidedAt ?? .distantPast
            try storeLocally(cloud)
        } else if let local {
            try write(local, to: cloudKeychain)
        }
    }

    /// Hält den Schlüssel als jüngste Entscheidung fest, hier und in iCloud.
    private func share(_ key: Decision, insteadOf removal: Decision) throws {
        var key = key
        key.decidedAt = max(Date(), (removal.decidedAt ?? .distantPast).addingTimeInterval(1))
        try storeLocally(key)
        try write(key, to: cloudKeychain)
    }

    /// Ein Entfernt-Vermerk bleibt stehen: Geräte, die ihn noch nicht kennen,
    /// brächten den Schlüssel sonst zurück.
    private func deleteCloudKey() {
        if let cloud = try? cloudDecision(), !cloud.hasKey { return }
        cloudKeychain.delete(account: Self.combinedAccount)
    }

    /// Eine neue Entscheidung ist immer jünger als die bekannte, auch wenn
    /// die Uhr eines anderen Geräts vorgeht.
    private func nextDecisionDate() -> Date {
        let known = (try? localDecision())?.decidedAt ?? .distantPast
        return max(Date(), known.addingTimeInterval(1))
    }

    /// Wirft, wenn der Schlüsselbund vorübergehend nicht lesbar ist (z. B.
    /// gesperrt): Das heißt nicht „kein Schlüssel" und wird nicht gemerkt.
    private func localDecision() throws -> Decision? {
        if hasLoaded { return cached }
        // Vor dem Lesen: Es kann einen alten Eintrag umziehen und damit ändern.
        let modifiedAt = keychain.modificationDate(account: Self.combinedAccount)
        var decision = try read(from: keychain)
        if decision?.decidedAt == nil { decision?.decidedAt = modifiedAt }
        cached = decision
        hasLoaded = true
        return cached
    }

    private func cloudDecision() throws -> Decision? { try read(from: cloudKeychain) }

    private func read(from store: any KeychainStoring) throws -> Decision? {
        switch store.readResult(account: Self.combinedAccount) {
        case .found(let json): return Decision(json: json)
        case .notFound: return nil
        case .failed(let status): throw KeychainError.unexpectedStatus(status)
        }
    }

    private func deleteLocally() {
        keychain.delete(account: Self.combinedAccount)
        cached = nil
        hasLoaded = true
    }

    private func storeLocally(_ decision: Decision) throws {
        // Der Schlüssel ist auch dann weg, wenn sich der Vermerk nicht speichern lässt.
        if !decision.hasKey { deleteLocally() }
        try write(decision, to: keychain)
        cached = decision
        hasLoaded = true
    }

    private func write(_ decision: Decision, to store: any KeychainStoring) throws {
        let json = String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)
        try store.save(json, account: Self.combinedAccount)
    }
}

/// Flüchtiger Credential-Store für isolierte App-Läufe, Tests und Previews.
///
/// Der Typ ist bewusst in allen Build-Konfigurationen verfügbar: Der
/// `-ui-testing-empty`-/Storage-Recovery-Startpfad wird auch vom release-nahen
/// Performance-Scheme kompiliert. Persistiert wird hier grundsätzlich nichts.
final class InMemoryEnableBankingCredentialStore: EnableBankingCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var applicationID: String?
    private var privateKeyPEM: String?

    init(applicationID: String?, privateKeyPEM: String?) {
        self.applicationID = applicationID
        self.privateKeyPEM = privateKeyPEM
    }

    func save(applicationID: String, privateKeyPEM: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.applicationID = applicationID
        self.privateKeyPEM = privateKeyPEM
    }

    func readApplicationID() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return applicationID
    }

    func readPrivateKey() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return privateKeyPEM
    }

    func remove(onAllDevices: Bool) {
        lock.lock()
        defer { lock.unlock() }
        applicationID = nil
        privateKeyPEM = nil
    }
}
