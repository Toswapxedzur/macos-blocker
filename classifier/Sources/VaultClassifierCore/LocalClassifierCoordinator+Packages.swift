import Foundation

// Signed model-package activation/rollback and local backups.
// Split out of LocalStore.swift (CLASSIFIER-INDEPENDENCE §7, Phase 5):
// same type, same behaviour.
extension LocalClassifierCoordinator {
    @discardableResult
    public func backupClassifierNow(at date: Date = .now) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard let configuration = state.backupConfiguration, configuration.isEnabled else {
            throw LocalBackupError.backupDisabled
        }
        return try ClassifierBackup().backup(
            state: state,
            package: activeVerifiedPackage,
            in: configuration.directoryURL(),
            at: date
        )
    }

    public func activateVerifiedModelPackage(_ verifiedPackage: VerifiedModelPackage) throws {
        try replacePackage(verifiedPackage, disposition: .forward)
    }

    public func activateRecordedRollbackModelPackage(_ verifiedPackage: VerifiedModelPackage) throws {
        try replacePackage(verifiedPackage, disposition: .explicitRollback)
    }

    func replacePackage(
        _ verifiedPackage: VerifiedModelPackage,
        disposition: SignedActivationDisposition
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        let manifest = verifiedPackage.manifest
        let identity = ActiveModelIdentity(
            kind: .signedPackage,
            packageID: manifest.packageID,
            taxonomyVersion: manifest.taxonomyVersion,
            modelVersion: manifest.modelVersion,
            seedChecksum: nil,
            releaseSequence: manifest.releaseSequence,
            payloadSHA256: manifest.payloadSHA256
        )
        guard identity.isStructurallyValid else { throw PackageManifestValidationError.storedPackageMismatch }
        let stamp = PackageReleaseStamp(manifest: manifest)
        switch disposition {
        case .forward:
            if let highWater = state.highestAcceptedSignedRelease, !stamp.isStrictlyNewer(than: highWater) {
                throw PackageManifestValidationError.nonMonotonicUpdate(current: highWater, candidate: stamp)
            }
        case .explicitRollback:
            guard state.signedRollbackIdentities.contains(identity) else {
                throw PackageManifestValidationError.nonMonotonicUpdate(
                    current: state.highestAcceptedSignedRelease ?? stamp,
                    candidate: stamp
                )
            }
        }
        var next = state
        if let current = next.activeModelIdentity, current.kind == .signedPackage {
            next.rememberSignedIdentityForRollback(current)
        }
        next.activeModelIdentity = identity
        if disposition == .forward { next.highestAcceptedSignedRelease = stamp }
        next.rememberSignedIdentityForRollback(identity)
        try publishState(next)
        activeVerifiedPackage = verifiedPackage.seedPackage
        verifiedPackagesForPublication[identity] = verifiedPackage.seedPackage
        let retained = stateFile.retainedModelIdentities
        verifiedPackagesForPublication = verifiedPackagesForPublication.filter { retained.contains($0.key) }
    }
}
