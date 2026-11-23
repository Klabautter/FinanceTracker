import Foundation
import Testing

@testable import FinanceTracker

@Suite("SyncEncryption")
struct SyncEncryptionTests {
    @Test("Datensätze und Belege werden mit AES-256-GCM ver- und entschlüsselt")
    func roundTripRecordsAndAttachments() throws {
        let key = SyncEncryption.generateMasterKey()
        #expect(key.count == SyncEncryption.keyLength)

        let plaintext = Data(#"{"merchant":"REWE","amount":"-43.27"}"#.utf8)
        let recordName = "transaction:11111111-1111-1111-1111-111111111111"

        let sealed = try SyncEncryption.seal(plaintext, key: key, recordName: recordName)
        #expect(sealed != plaintext)
        #expect(sealed.range(of: Data("REWE".utf8)) == nil)
        #expect(sealed.range(of: Data("-43.27".utf8)) == nil)

        let opened = try SyncEncryption.open(sealed, key: key, recordName: recordName)
        #expect(opened == plaintext)

        let receipt = Data("PDF-BELEG-GEHEIM".utf8)
        let sealedAsset = try SyncEncryption.sealAttachment(receipt, key: key, recordName: recordName)
        #expect(sealedAsset.range(of: Data("GEHEIM".utf8)) == nil)
        #expect(try SyncEncryption.openAttachment(sealedAsset, key: key, recordName: recordName) == receipt)
    }

    @Test("Vertauschte Record-ID (AAD), falscher Schlüssel oder Manipulation schlagen fehl")
    func rejectsTamperingAndSwappedRecordIDs() throws {
        let keyA = SyncEncryption.generateMasterKey()
        let keyB = SyncEncryption.generateMasterKey()
        let plaintext = Data("sensible finanzdaten".utf8)
        let sealed = try SyncEncryption.seal(plaintext, key: keyA, recordName: "transaction:aaa")

        // Falscher Schlüssel
        #expect(throws: SyncEncryptionError.decryptionFailed) {
            _ = try SyncEncryption.open(sealed, key: keyB, recordName: "transaction:aaa")
        }

        // Vertauschte Record-Kennung (Record-Swap-Angriff)
        #expect(throws: SyncEncryptionError.decryptionFailed) {
            _ = try SyncEncryption.open(sealed, key: keyA, recordName: "transaction:bbb")
        }

        // Record-Payload darf nicht als Attachment entschlüsselt werden (andere AAD-Domäne)
        #expect(throws: SyncEncryptionError.decryptionFailed) {
            _ = try SyncEncryption.openAttachment(sealed, key: keyA, recordName: "transaction:aaa")
        }

        // Manipuliertes Byte im Ciphertext
        var tampered = sealed
        tampered[tampered.count - 1] ^= 0xFF
        #expect(throws: SyncEncryptionError.decryptionFailed) {
            _ = try SyncEncryption.open(tampered, key: keyA, recordName: "transaction:aaa")
        }

        // Unbekannte Version
        var futureVersion = sealed
        futureVersion[SyncEncryption.magic.count] = 99
        #expect(throws: SyncEncryptionError.unsupportedFormat) {
            _ = try SyncEncryption.open(futureVersion, key: keyA, recordName: "transaction:aaa")
        }

        // Ungültige Schlüssellänge
        #expect(throws: SyncEncryptionError.invalidKeyLength) {
            _ = try SyncEncryption.seal(plaintext, key: Data([1, 2, 3]), recordName: "transaction:aaa")
        }
    }

    @Test("SyncRecordID kodiert und dekodiert stabil inkl. Composite-Keys")
    func recordIDRoundTrip() {
        let simple = SyncRecordID(entityKind: .transaction, entityKey: "abc-123")
        #expect(SyncRecordID(recordName: simple.recordName) == simple)

        let overrideID = SyncRecordID(entityKind: .transactionCollectionOverride, entityKey: "col-1|txn-2")
        #expect(SyncRecordID(recordName: overrideID.recordName) == overrideID)

        #expect(SyncRecordID(recordName: "unknown:123") == nil)
        #expect(SyncRecordID(recordName: "transaction:") == nil)
        #expect(SyncRecordID(recordName: "invalid") == nil)
    }
}
