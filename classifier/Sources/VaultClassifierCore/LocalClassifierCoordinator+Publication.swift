import Foundation

public enum LocalStatePublicationPhase: String, Codable, Sendable {
    case saving
    case unsaved
}

/// Independent of transient provider/action errors. A generation identifies the
/// exact current draft; controls for an older draft cannot discard a newer one.
public struct LocalStatePublicationStatus: Equatable, Codable, Sendable {
    public var generation: UInt64
    public var phase: LocalStatePublicationPhase
    public var issue: String?

    public init(generation: UInt64, phase: LocalStatePublicationPhase, issue: String?) {
        self.generation = generation
        self.phase = phase
        self.issue = issue
    }

    static let saveFailureMessage = "Classifier changes could not be saved. Your changes are still available in this session. Retry saving or discard the unsaved changes."
}

public enum LocalStatePublicationError: Error, LocalizedError {
    case unavailablePackage
    case accountingRequiresSave
    case releaseHistoryRequiresSave
    case savedDataUnverified

    public var errorDescription: String? {
        switch self {
        case .unavailablePackage:
            return "The saved Classifier package is unavailable. Your unsaved changes have been kept; retry saving before discarding them."
        case .accountingRequiresSave:
            return "Provider usage cannot be discarded safely with these connection changes. Your unsaved changes have been kept; retry saving first."
        case .savedDataUnverified:
            return "The saved Classifier data could not be verified. Your unsaved changes have been kept."
        case .releaseHistoryRequiresSave:
            return "The saved release history cannot be restored safely. Your unsaved changes have been kept; retry saving first."
        }
    }
}

extension LocalClassifierCoordinator {
    /// All ordinary coordinator mutations call this while holding `lock`.
    /// The clean-flush shutdown fence therefore also seals late settings,
    /// collection and provider-record completions, not just inference results.
    func publishState(_ candidate: LocalClassifierState) throws {
        try shutdownSignal.checkCancellation()
        try stateFile.save(candidate)
        state = candidate
    }

    public var publicationURL: URL { stateFile.url }
    public var publicationStatus: LocalStatePublicationStatus? { stateFile.publicationStatus }

    /// Last fully published state, even when a newer draft is saving/unsaved.
    /// In particular, App failure reservations may only retire against this
    /// acknowledged cache, not against an unpersisted session projection.
    public func persistedSnapshot() -> LocalClassifierState? { stateFile.persistedSnapshot }

    public func isVideoClassificationPublished(_ classification: VideoClassification) -> Bool {
        lock.withLock {
            guard state.workspaceCatalog.videoClassification(classifierTypeID: classification.classifierTypeID,
                platformID: classification.platformID, entryID: classification.entryID) == classification,
                let saved = stateFile.persistedSnapshot else { return false }
            return saved.workspaceCatalog.videoClassification(classifierTypeID: classification.classifierTypeID,
                platformID: classification.platformID, entryID: classification.entryID) == classification
        }
    }

    @discardableResult
    public func flushPendingPublication() -> LocalStatePublicationStatus? {
        lock.withLock { stateFile.flushSynchronously() }
    }

    /// Atomically fences final classification admission after a clean flush.
    /// Retry/Discard remain available if a later external mutation fails.
    @discardableResult
    public func beginShutdownIfPublished() -> LocalStatePublicationStatus? {
        lock.withLock {
            if let status = stateFile.flushSynchronously() { return status }
            shutdownSignal.request()
            onVideoReclassifiedCallback = nil
            return nil
        }
    }

    @discardableResult
    public func retryPendingPublication(generation: UInt64) -> Bool {
        lock.withLock { stateFile.retryPendingPublication(generation: generation) }
    }

    /// Explicit Discard first repairs any partial day/main publication to the
    /// last successful full state, then replaces session state. A storage/schema
    /// refusal keeps both the active draft and its error; it never means discard.
    /// This can perform disk IO and should be called off the UI thread.
    @discardableResult
    public func discardPendingPublication(generation: UInt64) throws -> Bool {
        try lock.withLock {
            guard let restored = try stateFile.discardPendingPublication(generation: generation, restoring: { saved in
                var candidate = saved
                // Discard can undo configuration/results, never requests that
                // already happened. Separate provider ledgers are not touched.
                candidate.workspaceCatalog.providerRequestRecords = try Self.retainingAccounting(
                    saved.workspaceCatalog.providerRequestRecords, current: state.workspaceCatalog.providerRequestRecords)
                candidate.workspaceCatalog.tokenUsage = try Self.retainingAccounting(
                    saved.workspaceCatalog.tokenUsage, current: state.workspaceCatalog.tokenUsage)
                // Existing recorded package rollback changes the active package
                // without rewinding the accepted release high-water mark.
                if let current = state.highestAcceptedSignedRelease {
                    if let previous = candidate.highestAcceptedSignedRelease,
                       current != previous, !current.isStrictlyNewer(than: previous) {
                        throw LocalStatePublicationError.releaseHistoryRequiresSave
                    }
                    candidate.highestAcceptedSignedRelease = current
                }
                for identity in state.signedRollbackIdentities.reversed() {
                    candidate.rememberSignedIdentityForRollback(identity)
                }
                if let identity = candidate.activeModelIdentity {
                    candidate.rememberSignedIdentityForRollback(identity)
                }
                guard candidate.workspaceCatalog.providerRequestRecords.allSatisfy({ record in
                    candidate.workspaceCatalog.providerProfiles.contains { $0.id == record.profileID }
                }) else { throw LocalStatePublicationError.accountingRequiresSave }
                try candidate.workspaceCatalog.validate()
                if let identity = candidate.activeModelIdentity,
                   self.verifiedPackagesForPublication[identity] == nil {
                    throw LocalStatePublicationError.unavailablePackage
                }
                return candidate
            }) else { return false }
            state = restored
            if let identity = restored.activeModelIdentity,
               let package = verifiedPackagesForPublication[identity] { activeVerifiedPackage = package }
            verifiedPackagesForPublication = verifiedPackagesForPublication.filter {
                stateFile.retainedModelIdentities.contains($0.key)
            }
            return true
        }
    }

    private static func retainingAccounting<Record: Identifiable & Equatable>(
        _ saved: [Record], current: [Record]
    ) throws -> [Record] where Record.ID: Hashable {
        var records: [Record.ID: Record] = [:]
        var result: [Record] = []
        for record in current + saved {
            if let previous = records[record.id] {
                guard previous == record else { throw LocalStatePublicationError.accountingRequiresSave }
            } else {
                records[record.id] = record
                result.append(record)
            }
        }
        return result
    }
}
