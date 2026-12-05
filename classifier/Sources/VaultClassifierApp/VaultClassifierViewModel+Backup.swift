import Foundation
import VaultClassifierCore
import VaultClassifierBridge

/// Keeps headless fixtures away from real credentials and lets failures cross
/// the same boundary as the platform store used by the normal app.
struct BackupOwnerCodeAccess {
    var exists: () throws -> Bool
    var set: (String) throws -> Void
    var verify: (String) throws -> Bool

    static let live = Self(
        exists: { try LocalBackupOwnerCodeStore.hasOwnerCode },
        set: { try LocalBackupOwnerCodeStore.setOwnerCode($0) },
        verify: { try LocalBackupOwnerCodeStore.verifyOwnerCode($0) }
    )
    static let unavailable = Self(
        exists: { throw LocalBackupError.ownerCodeUnavailable },
        set: { _ in throw LocalBackupError.ownerCodeUnavailable },
        verify: { _ in throw LocalBackupError.ownerCodeUnavailable }
    )
}

// Local encrypted backups: owner code, unlock, configuration and on-demand snapshots.
// Split out of VaultClassifierApp.swift (CLASSIFIER-INDEPENDENCE §7, Phase 5):
// same type, same behaviour — pinned by ViewModelCharacterizationTests.
@MainActor
extension VaultClassifierViewModel {
    /// Status inspection cannot grant or revoke the existing app-session lock.
    /// Startup contains this error in backup state so unrelated tagging starts.
    func refreshBackupOwnerCodeStatus(reportIssue: Bool = true) {
        do {
            hasBackupOwnerCode = try backupOwnerCodeAccess.exists()
            backupOwnerCodeIssue = nil
        } catch {
            hasBackupOwnerCode = nil
            backupOwnerCodeIssue = error.localizedDescription
        }
        if reportIssue { issue = backupOwnerCodeIssue }
    }

    func setBackupOwnerCode() {
        do {
            try backupOwnerCodeAccess.set(backupOwnerCode)
            backupOwnerCode = ""
            hasBackupOwnerCode = true
            backupOwnerCodeIssue = nil
            backupUnlocked = true
            backupNotice = "Backup controls are unlocked for this app session."
            issue = nil
        } catch {
            backupNotice = nil
            issue = error.localizedDescription
        }
    }

    func unlockBackupMode() {
        do {
            let matches = try backupOwnerCodeAccess.verify(backupOwnerCode)
            backupOwnerCodeIssue = nil
            guard matches else {
                backupUnlocked = false
                backupNotice = nil
                issue = "The local backup owner code did not match."
                return
            }
            backupOwnerCode = ""
            hasBackupOwnerCode = true
            backupUnlocked = true
            backupNotice = "Backup controls are unlocked for this app session."
            issue = nil
        } catch {
            backupUnlocked = false
            backupNotice = nil
            hasBackupOwnerCode = nil
            backupOwnerCodeIssue = error.localizedDescription
            issue = backupOwnerCodeIssue
        }
    }

    func saveBackupConfiguration() {
        do {
            guard backupUnlocked else { throw AppInputError.backupLocked }
            let configuration = LocalBackupConfiguration(
                isEnabled: backupEnabled,
                directoryPath: backupDirectory
            )
            try coordinator?.updateLocalBackupConfiguration(configuration)
            refreshLocalState()
            backupNotice = backupEnabled
                ? "Private local snapshots are enabled. Use Create backup now when you want a new snapshot."
                : "Local backups are off. Existing snapshots were left untouched."
            issue = nil
        } catch {
            backupNotice = nil
            issue = error.localizedDescription
        }
    }

    func backupClassifierNow() {
        do {
            guard backupUnlocked else { throw AppInputError.backupLocked }
            let destination = try coordinator?.backupClassifierNow()
            backupNotice = destination.map { "Content tagging snapshot created in \($0.lastPathComponent)." }
            issue = nil
        } catch {
            backupNotice = nil
            issue = error.localizedDescription
        }
    }

    func loadBackupConfiguration(from configuration: LocalBackupConfiguration?) {
        let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Vault Classifier Backups", isDirectory: true)
            .path
        backupDirectory = configuration?.directoryPath ?? defaultDirectory
        backupEnabled = configuration?.isEnabled ?? false
    }
}
