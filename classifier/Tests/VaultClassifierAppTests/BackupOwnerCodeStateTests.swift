import Foundation
import XCTest
import VaultClassifierCore
@testable import VaultClassifierApp

@MainActor
final class BackupOwnerCodeStateTests: XCTestCase {
    private var directory: URL!
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        LocalStateFile.flushAllPendingWrites()
        try? FileManager.default.removeItem(at: directory)
    }
    private func backup(_ vm: VaultClassifierViewModel) throws -> [String: Any] {
        try XCTUnwrap(vm.mcpSnapshot(section: "backup")?["backup"] as? [String: Any])
    }

    func testUnavailableStartupDoesNotAbortClassifierOrClaimAbsence() throws {
        let vm = try VaultClassifierViewModel(headlessVaultDirectory: directory)
        XCTAssertNotNil(vm.coordinator)
        XCTAssertNotNil(vm.localState)
        XCTAssertNil(vm.issue, "Startup failure stays local to backup status")
        let state = try backup(vm)
        XCTAssertTrue(state["hasOwnerCode"] is NSNull)
        XCTAssertEqual(state["ownerCodeStatus"] as? String, "unavailable")
        XCTAssertEqual(state["ownerCodeIssue"] as? String, LocalBackupError.ownerCodeUnavailable.localizedDescription)
        XCTAssertEqual(state["unlocked"] as? Bool, false)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(state))
    }

    func testExplicitStatusRetryRecoversWithoutWritingOrUnlocking() throws {
        var unavailable = true
        var exists = false
        let access = BackupOwnerCodeAccess(exists: {
            if unavailable { throw LocalBackupError.ownerCodeUnavailable }
            return exists
        }, set: { _ in XCTFail("Inspection must not write credentials") },
           verify: { _ in XCTFail("Inspection must not verify a code"); return false })
        let vm = try VaultClassifierViewModel(headlessVaultDirectory: directory, backupOwnerCodeAccess: access)
        XCTAssertNotNil(vm.mcpPerform(action: "refreshBackupOwnerCode", data: [:]).issue)
        unavailable = false
        XCTAssertNil(vm.mcpPerform(action: "refreshBackupOwnerCode", data: [:]).issue)
        XCTAssertEqual(try backup(vm)["ownerCodeStatus"] as? String, "missing")
        XCTAssertEqual(try backup(vm)["hasOwnerCode"] as? Bool, false)
        exists = true
        XCTAssertNil(vm.mcpPerform(action: "refreshBackupOwnerCode", data: [:]).issue)
        XCTAssertEqual(try backup(vm)["ownerCodeStatus"] as? String, "present")
        XCTAssertFalse(vm.backupUnlocked)
        vm.backupUnlocked = true // A previously authorized app-session grant.
        unavailable = true
        XCTAssertNotNil(vm.mcpPerform(action: "refreshBackupOwnerCode", data: [:]).issue)
        XCTAssertTrue(vm.backupUnlocked, "Status inspection preserves existing session semantics")
        XCTAssertTrue(try backup(vm)["hasOwnerCode"] is NSNull)
    }

    func testExplicitUnlockDistinguishesMismatchFromStorageFailureAndRecovers() throws {
        var failure = true
        var matches = false
        let access = BackupOwnerCodeAccess(exists: { true }, set: { _ in XCTFail("Unlock must not replace a code") },
            verify: { _ in
                if failure { throw LocalBackupError.ownerCodeUnavailable }
                return matches
            })
        let vm = try VaultClassifierViewModel(headlessVaultDirectory: directory, backupOwnerCodeAccess: access)
        vm.backupUnlocked = true
        let denied = vm.mcpPerform(action: "unlockBackup", data: ["ownerCode": "synthetic-code"])
        XCTAssertEqual(denied.issue, LocalBackupError.ownerCodeUnavailable.localizedDescription)
        XCTAssertFalse(vm.backupUnlocked, "Explicit failed unlock continues to revoke the grant")
        XCTAssertEqual(try backup(vm)["ownerCodeStatus"] as? String, "unavailable")
        failure = false
        let mismatch = vm.mcpPerform(action: "unlockBackup", data: ["ownerCode": "synthetic-code"])
        XCTAssertEqual(mismatch.issue, "The local backup owner code did not match.")
        XCTAssertFalse(vm.backupUnlocked)
        let unknown = try backup(vm)
        XCTAssertEqual(unknown["ownerCodeStatus"] as? String, "unknown")
        XCTAssertTrue(unknown["hasOwnerCode"] is NSNull, "Mismatch does not prove absence")
        XCTAssertTrue(unknown["ownerCodeIssue"] is NSNull, "The successful lookup no longer has a storage failure")
        XCTAssertNil(vm.mcpPerform(action: "refreshBackupOwnerCode", data: [:]).issue)
        XCTAssertEqual(try backup(vm)["ownerCodeStatus"] as? String, "present")
        matches = true
        XCTAssertNil(vm.mcpPerform(action: "unlockBackup", data: ["ownerCode": "synthetic-code"]).issue)
        XCTAssertTrue(vm.backupUnlocked)
        XCTAssertEqual(try backup(vm)["ownerCodeStatus"] as? String, "present")
        XCTAssertTrue(vm.backupOwnerCode.isEmpty)
    }
}
