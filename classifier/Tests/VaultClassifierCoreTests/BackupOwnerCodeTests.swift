#if canImport(Security)
import Foundation
import Security
import XCTest
@testable import VaultClassifierCore

final class BackupOwnerCodeTests: XCTestCase {
    private let identity: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "test-only-backup-owner",
        kSecAttrAccount: "owner-code-sha256",
    ]
    private let oldVerifier = Data(repeating: 1, count: 32)
    private let newVerifier = Data(repeating: 2, count: 32)

    func testLookupDistinguishesConfirmedAbsenceFromUnavailableStorage() throws {
        XCTAssertNil(try LocalBackupOwnerCodeStore.keychainVerifier(status: errSecItemNotFound, value: nil))
        XCTAssertEqual(try LocalBackupOwnerCodeStore.keychainVerifier(status: errSecSuccess, value: oldVerifier), oldVerifier)
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable] {
            XCTAssertThrowsError(try LocalBackupOwnerCodeStore.keychainVerifier(status: status, value: nil)) {
                XCTAssertEqual($0 as? LocalBackupError, .keychainLookup(status))
            }
        }
    }

    func testSuccessfulLookupWithMalformedVerifierIsNotAbsence() {
        let malformedValues: [Any?] = [nil, "wrong-type", Data(), Data(repeating: 1, count: 31), Data(repeating: 1, count: 33)]
        for value in malformedValues {
            XCTAssertThrowsError(try LocalBackupOwnerCodeStore.keychainVerifier(status: errSecSuccess, value: value)) {
                XCTAssertEqual($0 as? LocalBackupError, .invalidStoredOwnerCode)
            }
        }
    }

    func testReplacementPreservesExistingAccessAttributes() throws {
        var item = identity
        item[kSecValueData] = oldVerifier
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel] = "Existing owner"
        let original = item
        try LocalBackupOwnerCodeStore.saveVerifier(newVerifier, identity: identity, update: { query, changes in
            XCTAssertEqual(query as NSDictionary, self.identity as NSDictionary)
            for (key, value) in changes as! [CFString: Any] { item[key] = value }
            return errSecSuccess
        }, add: { _ in XCTFail("Replacement must preserve the existing item"); return errSecDuplicateItem })
        var expected = original
        expected[kSecValueData] = newVerifier
        XCTAssertEqual(item as NSDictionary, expected as NSDictionary)
    }

    func testDeniedReplacementPreservesVerifierAndDoesNotCreate() {
        for failure in [errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable] {
            XCTAssertThrowsError(try LocalBackupOwnerCodeStore.saveVerifier(newVerifier, identity: identity,
                update: { _, _ in failure },
                add: { _ in XCTFail("Denied access does not establish absence"); return errSecSuccess }
            )) { XCTAssertEqual($0 as? LocalBackupError, .keychain(failure)) }
        }
    }

    func testConfirmedMissingVerifierIsCreatedWithDeviceOnlyProtection() throws {
        var created: NSDictionary?
        try LocalBackupOwnerCodeStore.saveVerifier(newVerifier, identity: identity,
            update: { _, _ in errSecItemNotFound }, add: { attributes in
                created = attributes as NSDictionary
                return errSecSuccess
            })
        var expected = identity
        expected[kSecValueData] = newVerifier
        expected[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        XCTAssertEqual(created, expected as NSDictionary)
    }

    func testFailedCreationReportsFailure() {
        XCTAssertThrowsError(try LocalBackupOwnerCodeStore.saveVerifier(newVerifier, identity: identity,
            update: { _, _ in errSecItemNotFound }, add: { _ in errSecAuthFailed }
        )) { XCTAssertEqual($0 as? LocalBackupError, .keychain(errSecAuthFailed)) }
    }

    func testConcurrentCreatorIsPreservedWithoutRetry() {
        var current: Data?
        var updates = 0
        var additions = 0
        XCTAssertThrowsError(try LocalBackupOwnerCodeStore.saveVerifier(newVerifier, identity: identity,
            update: { _, _ in updates += 1; return errSecItemNotFound }, add: { _ in
                additions += 1
                current = self.oldVerifier // Another writer won the creation race.
                return errSecDuplicateItem
            }
        )) { XCTAssertEqual($0 as? LocalBackupError, .keychain(errSecDuplicateItem)) }
        XCTAssertEqual(current, oldVerifier)
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(additions, 1)
    }
}
#endif
