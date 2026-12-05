import Foundation
import XCTest
@testable import VaultClassifierCore

final class ProtectedBackupOwnerCodeTests: XCTestCase {
    func testMissingFileIsTheOnlyReadFailureThatMeansAbsent() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertNil(try LocalBackupOwnerCodeStore.loadProtectedVerifier(at: url, decrypt: { _ in
            XCTFail("A missing file cannot be decrypted"); return Data()
        }))
        XCTAssertThrowsError(try LocalBackupOwnerCodeStore.loadProtectedVerifier(at: url,
            read: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) },
            decrypt: { _ in XCTFail("A failed read cannot be decrypted"); return Data() }
        )) { XCTAssertEqual($0 as? LocalBackupError, .ownerCodeUnavailable) }
    }

    func testDecryptionFailureAndMalformedVerifierPreserveCiphertext() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ciphertext = Data([1, 2, 3, 4])
        try ciphertext.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try LocalBackupOwnerCodeStore.loadProtectedVerifier(at: url, decrypt: { _ in
            throw NSError(domain: "test-only-decryption-denied", code: 1)
        })) { XCTAssertEqual($0 as? LocalBackupError, .ownerCodeUnavailable) }
        for count in [0, 31, 33] {
            XCTAssertThrowsError(try LocalBackupOwnerCodeStore.loadProtectedVerifier(at: url,
                decrypt: { _ in Data(repeating: 1, count: count) }
            )) { XCTAssertEqual($0 as? LocalBackupError, .invalidStoredOwnerCode) }
            XCTAssertEqual(try Data(contentsOf: url), ciphertext)
        }
        let verifier = Data(repeating: 1, count: 32)
        XCTAssertEqual(try LocalBackupOwnerCodeStore.loadProtectedVerifier(at: url, decrypt: {
            XCTAssertEqual($0, ciphertext); return verifier
        }), verifier)
        XCTAssertEqual(try Data(contentsOf: url), ciphertext)
    }
}
