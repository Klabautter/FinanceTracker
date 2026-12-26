import Foundation
import Security
import Testing

@testable import FinanceTracker

/// Schlüsselbund im Arbeitsspeicher; `isUnavailable` lehnt jeden Zugriff ab.
final class InMemoryKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var dates: [String: Date] = [:]
    private var unavailable = false

    var isUnavailable: Bool {
        get { lock.withLock { unavailable } }
        set { lock.withLock { unavailable = newValue } }
    }

    func save(_ value: String, account: String) throws {
        try lock.withLock {
            if unavailable { throw KeychainError.unexpectedStatus(errSecNotAvailable) }
            values[account] = value
            dates[account] = Date()
        }
    }

    func readResult(account: String) -> KeychainStore.ReadResult {
        lock.withLock {
            if unavailable { return .failed(errSecNotAvailable) }
            return values[account].map { .found($0) } ?? .notFound
        }
    }

    func modificationDate(account: String) -> Date? { lock.withLock { dates[account] } }

    func setModificationDate(_ date: Date, account: String) { lock.withLock { dates[account] = date } }

    func delete(account: String) {
        lock.withLock { if !unavailable { values[account] = nil } }
    }
}

@Suite("Enable-Banking-Schlüssel auf mehreren Geräten")
struct EnableBankingCredentialSharingTests {
    /// Eintrag einer App-Version ohne Zeitpunkt.
    private static let undatedEntry = #"{"applicationID":"app","privateKeyPEM":"alt"}"#

    /// - Parameter storedAt: wann die ältere App-Version den Eintrag schrieb.
    private func device(
        cloud: InMemoryKeychain, storedEntry: String? = nil, storedAt: Date = Date(timeIntervalSinceNow: -86_400)
    ) throws -> KeychainEnableBankingCredentialStore {
        let keychain = InMemoryKeychain()
        if let storedEntry {
            try keychain.save(storedEntry, account: "credentials")
            keychain.setModificationDate(storedAt, account: "credentials")
        }
        return KeychainEnableBankingCredentialStore(keychain: keychain, cloudKeychain: cloud)
    }

    @Test("Ein entfernter Schlüssel kommt nicht vom anderen Gerät zurück, ein neuer gilt wieder überall")
    func removalWinsUntilKeyIsEnteredAgain() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        let iphone = try device(cloud: cloud)
        try mac.syncWithCloudKeychain()
        try iphone.syncWithCloudKeychain()
        #expect(iphone.readPrivateKey() == "alt")

        try mac.remove(onAllDevices: true)
        try iphone.syncWithCloudKeychain()
        try mac.syncWithCloudKeychain()
        #expect(iphone.readPrivateKey() == nil)
        #expect(mac.readPrivateKey() == nil)

        try iphone.save(applicationID: "app", privateKeyPEM: "neu")
        try iphone.syncWithCloudKeychain()
        try mac.syncWithCloudKeychain()
        #expect(mac.readPrivateKey() == "neu")
        #expect(iphone.readPrivateKey() == "neu")
    }

    @Test("Schreibt eine ältere App-Version den Schlüssel zurück, bleibt er hier entfernt")
    func undatedCopyDoesNotUndoRemoval() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try mac.remove(onAllDevices: true)
        try cloud.save(Self.undatedEntry, account: "credentials")

        try mac.syncWithCloudKeychain()
        #expect(mac.readPrivateKey() == nil)

        // Nach dem Update folgt auch das andere Gerät.
        let updated = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try updated.syncWithCloudKeychain()
        #expect(updated.readPrivateKey() == nil)
    }

    @Test("War iCloud beim Entfernen nicht erreichbar, trägt der nächste Abgleich es nach")
    func removalIsDeliveredLater() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        let iphone = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try mac.syncWithCloudKeychain()

        cloud.isUnavailable = true
        try mac.remove(onAllDevices: true)
        cloud.isUnavailable = false
        try mac.syncWithCloudKeychain()
        try iphone.syncWithCloudKeychain()

        #expect(mac.readPrivateKey() == nil)
        #expect(iphone.readPrivateKey() == nil)
    }

    @Test("Ohne geteilten Schlüssel betrifft das Entfernen nur dieses Gerät")
    func localRemovalKeepsOtherDevice() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        let iphone = try device(cloud: cloud, storedEntry: Self.undatedEntry)

        try mac.remove(onAllDevices: false)
        try iphone.syncWithCloudKeychain()

        #expect(mac.readPrivateKey() == nil)
        #expect(iphone.readPrivateKey() == "alt")
    }

    @Test("Wer das Teilen neu einschaltet, behält seinen Schlüssel und verteilt ihn")
    func newlySharedKeyOutlivesEarlierRemoval() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        let iphone = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try mac.syncWithCloudKeychain()
        try mac.remove(onAllDevices: true)

        try iphone.startSharingWithCloudKeychain()
        try mac.syncWithCloudKeychain()
        #expect(iphone.readPrivateKey() == "alt")
        #expect(mac.readPrivateKey() == "alt")
    }

    @Test("Ein anderer, vor dem Entfernen geladener Schlüssel kommt nicht zurück")
    func olderDifferentKeyStaysRemoved() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: #"{"applicationID":"app","privateKeyPEM":"neu"}"#)
        let iphone = try device(cloud: cloud, storedEntry: Self.undatedEntry, storedAt: Date(timeIntervalSinceNow: -172_800))
        try mac.remove(onAllDevices: true)
        // Die ältere Version auf dem iPhone teilt ihren Schlüssel noch einmal.
        try cloud.save(Self.undatedEntry, account: "credentials")

        try mac.syncWithCloudKeychain()
        try iphone.syncWithCloudKeychain()
        try mac.syncWithCloudKeychain()
        #expect(mac.readPrivateKey() == nil)
        #expect(iphone.readPrivateKey() == nil)
    }

    @Test("Ein nach dem Entfernen in einer älteren App-Version geladener Schlüssel gilt nach dem Update überall")
    func keyLoadedAfterRemovalWins() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try mac.remove(onAllDevices: true)

        let iphone = try device(
            cloud: cloud, storedEntry: #"{"applicationID":"app","privateKeyPEM":"neu"}"#, storedAt: Date(timeIntervalSinceNow: 60)
        )
        try iphone.syncWithCloudKeychain()
        try mac.syncWithCloudKeychain()
        #expect(iphone.readPrivateKey() == "neu")
        #expect(mac.readPrivateKey() == "neu")
    }

    @Test("Verschiedene Schlüssel aus älteren App-Versionen: Der zuletzt geladene gilt auf beiden Geräten", arguments: [true, false])
    func newestOfTwoOldKeysWins(newerSyncsFirst: Bool) throws {
        let cloud = InMemoryKeychain()
        let newer = try device(cloud: cloud, storedEntry: #"{"applicationID":"app","privateKeyPEM":"neu"}"#)
        let older = try device(cloud: cloud, storedEntry: Self.undatedEntry, storedAt: Date(timeIntervalSinceNow: -172_800))
        for device in newerSyncsFirst ? [newer, older, newer] : [older, newer, older] { try device.syncWithCloudKeychain() }
        #expect(newer.readPrivateKey() == "neu")
        #expect(older.readPrivateKey() == "neu")
    }

    @Test("Ein aus iCloud übernommener Schlüssel ohne Zeitpunkt gilt nicht als gerade geladen")
    func adoptedUndatedKeyIsNotNew() throws {
        let cloud = InMemoryKeychain()
        let mac = try device(cloud: cloud, storedEntry: Self.undatedEntry)
        try mac.remove(onAllDevices: true)
        try cloud.save(Self.undatedEntry, account: "credentials")

        let iphone = try device(cloud: cloud)
        try iphone.syncWithCloudKeychain()
        try #require(iphone.readPrivateKey() == "alt")
        try mac.syncWithCloudKeychain()
        try iphone.syncWithCloudKeychain()
        #expect(iphone.readPrivateKey() == nil)
        #expect(mac.readPrivateKey() == nil)
    }
}
