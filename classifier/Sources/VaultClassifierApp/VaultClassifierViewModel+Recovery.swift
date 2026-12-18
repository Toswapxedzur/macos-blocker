import Foundation
import VaultClassifierCore
import VaultClassifierBridge
import VaultClassifierResearch

/// Captures the choices that make an observed request meaningful. Operational
/// limits are read at dispatch; changing a model, identity or tagging definition
/// instead invalidates the old pending work.
struct ClassificationRecoveryContext: Equatable {
    struct Group: Equatable {
        var id: String
        var treeID: String
        var treeRevision: Int
        var modelVersion: String
        var entryTypes: [String]
        var accountID: String
    }
    var groups: [Group]
}

struct PendingCloudClassification {
    var platform: String
    var item: NativeVideoTagsBatchItem
    var context: ClassificationRecoveryContext
    var failures: Int
    /// Nil while this item is queued or running. There is only one app timer,
    /// regardless of how many entries are waiting for the same connection.
    var nextAttemptAt: Date?
}

@MainActor
extension VaultClassifierViewModel {
    static func classificationUnderlyingError(_ error: any Error) -> any Error {
        if let failure = error as? ChatGPTClassificationFailure {
            return classificationUnderlyingError(failure.underlying)
        }
        if let pending = error as? ChatGPTRecoveryPending {
            return classificationUnderlyingError(pending.underlying)
        }
        return error
    }

    static func isMalformedClassificationAnswer(_ error: any Error) -> Bool {
        // Only the classification decoder runs after response.completed.
        // A malformed or oversized SSE frame may be a partial transmission.
        (classificationUnderlyingError(error) as? CloudClassificationError) == .invalidOutput
    }

    func classificationRecoveryContext(platformID: String) -> ClassificationRecoveryContext? {
        guard !isShuttingDown, let coordinator,
              coordinator.enabledClassificationPlatformIDs().contains(platformID) else { return nil }
        let types = LocalClassifierCoordinator.orderedTypes(for: platformID, in: coordinator.snapshot().workspaceCatalog)
            .filter { !$0.isPaused }
        guard !types.isEmpty else { return nil }
        return ClassificationRecoveryContext(groups: types.map { type in
            // A disconnected status has no current identity. Keep the selected
            // account's pending work; an actual switch to another account drops it.
            let account = type.classificationProvider == .chatGPT
                ? (chatGPTStatus.accountID.isEmpty ? type.chatGPT.accountID : chatGPTStatus.accountID) : ""
            return .init(id: type.id, treeID: type.treeID, treeRevision: type.treeRevision,
                         modelVersion: type.cloudModelVersion, entryTypes: type.enabledYouTubeEntryTypes,
                         accountID: account)
        })
    }

    func canRecoverClassification(_ pending: PendingCloudClassification) -> Bool {
        pending.context == classificationRecoveryContext(platformID: pending.platform)
            && coordinator?.permitsNewClassification(platformID: pending.platform,
                entryID: pending.item.entryID, entryType: pending.item.entryType) == true
    }

    /// A request from the browser is the only way a saved failure becomes active
    /// again. No startup, connection or model refresh enumerates the durable queue.
    func canRetryAutomatically(_ failure: FailedCloudClassification) -> Bool {
        guard failure.deniedBeforeInference != true, failure.retryModelRepair == nil,
              usesOnlyChatGPT(platform: failure.platform) else { return false }
        // Old reservations only saved the presentation code. Never extend this
        // inference to generic invalid output, unknown providers or API keys.
        let legacy = failure.retryWithoutDispatch == false
            && (failure.code == .serviceUnavailable || failure.code == .connectionIssue)
        return failure.retryWithoutDispatch == true || (failure.retryMissingAnswer ?? legacy)
    }

    func usesOnlyChatGPT(platform: String) -> Bool {
        guard let coordinator else { return false }
        let types = LocalClassifierCoordinator.orderedTypes(for: platform,
            in: coordinator.snapshot().workspaceCatalog).filter { !$0.isPaused }
        return !types.isEmpty && types.allSatisfy { $0.classificationProvider == .chatGPT }
    }

    func observeRetryableFailure(platformID: String, item: NativeVideoTagsBatchItem) {
        let key = Self.inFlightKey(platformID, item.entryID)
        reconcilePendingClassifications()
        if var pending = pendingCloudClassifications[key] {
            pending.item = item
            pendingCloudClassifications[key] = pending
            return
        }
        guard let context = classificationRecoveryContext(platformID: platformID) else { return }
        pendingCloudClassifications[key] = .init(platform: platformID, item: item, context: context,
            failures: 1, nextAttemptAt: Date().addingTimeInterval(1))
        schedulePendingClassificationRecovery()
    }

    func recordClassificationFailure(platformID: String, item: NativeVideoTagsBatchItem,
                                     error: any Error, context: ClassificationRecoveryContext) {
        let key = Self.inFlightKey(platformID, item.entryID)
        let failedAttempt = error as? ChatGPTClassificationFailure
        let chatGPTSelected = coordinator?.snapshot().workspaceCatalog.classifierTypes.contains {
            $0.applicablePlatformIDs.contains(platformID) && $0.classificationProvider == .chatGPT
        } == true
        // An explicit repair can leave a timed Retry-After in force. That
        // local wait carries the old reason but is not a new refusal.
        let denied = chatGPTSelected && failedAttempt?.retryAt == nil
            && (failedAttempt?.underlying as? ChatGPTProviderFailure)?.deniedBeforeInference == true
        let undispatched = chatGPTSelected && !denied && failedAttempt?.dispatched == false
        // The engine wrapper proves both the provider and a completed dispatched
        // attempt. A generic invalidOutput could belong to another provider.
        let malformed = failedAttempt?.dispatched == true && Self.isMalformedClassificationAnswer(error)
        let message = error.localizedDescription
        issue = message
        classificationIssueOwner = (key, message)
        failedCloudClassifications[key] = .init(platform: platformID, item: item,
            code: Self.taggingFailureCode(error), retryWhenSeen: malformed,
            retryWithoutDispatch: undispatched, deniedBeforeInference: denied ? true : nil)
        failedCloudClassifications[key]?.retryMissingAnswer = failedAttempt?.missingAnswer == true
        if let failure = failedCloudClassifications[key], canRetryAutomatically(failure) {
            let failures = min((pendingCloudClassifications[key]?.failures ?? 0) + 1, 5)
            let delay = undispatched ? ChatGPTRecoveryPending.delay(attempt: failures)
                : [1.0, 2, 5, 10, 30][failures - 1]
            let backoff = Date().addingTimeInterval(delay)
            let providerRetry = failedAttempt?.retryAt ?? (failedAttempt?.underlying as? ChatGPTProviderFailure)?.retryAfter
            let nextAttempt = providerRetry.map { max(backoff, $0) } ?? backoff
            pendingCloudClassifications[key] = .init(platform: platformID, item: item,
                context: context, failures: failures, nextAttemptAt: nextAttempt)
        } else {
            pendingCloudClassifications.removeValue(forKey: key)
        }
        schedulePendingClassificationRecovery()
    }

    func clearClassificationIssue(for key: String) {
        guard let owner = classificationIssueOwner, owner.key == key else { return }
        classificationIssueOwner = nil
        // Another settings/save action can replace the banner while this item
        // waits. Recovery owns only the unchanged message it originally set.
        if issue == owner.message {
            issue = nil
            onWebStateChange?()
        }
    }

    func removePendingClassification(_ key: String) {
        if pendingCloudClassifications.removeValue(forKey: key) != nil {
            schedulePendingClassificationRecovery()
        }
    }

    /// Consume one-shot permissions and zero-dispatch proof before admission.
    /// Missing-answer eligibility survives until a result or terminal failure.
    func reserveClassificationRetries(_ items: [String: NativeVideoTagsBatchItem]) -> Bool {
        guard !items.isEmpty, classificationFailureStore != nil else { return false }
        // Commit all reservations for a single timer tick together. Avoid
        // serializing thousands of unrelated saved failures once per card.
        var changes: [String: FailedCloudClassification] = [:]
        for (key, item) in items {
            guard var reserved = failedCloudClassifications[key] else { return false }
            reserved.item = item
            if reserved.retryMissingAnswer == nil {
                reserved.retryMissingAnswer = reserved.code == .connectionIssue || reserved.code == .serviceUnavailable
            }
            reserved.retryWithoutDispatch = false
            reserved.retryWhenSeen = false
            reserved.deniedBeforeInference = nil
            changes[key] = reserved
        }
        let previous = failedCloudClassifications
        failedCloudClassifications.merge(changes) { _, new in new }
        guard persistFailedClassifications() else {
            failedCloudClassifications = previous
            return false
        }
        return true
    }

    /// A cancelled admission can restore explicit zero-dispatch proof for this
    /// process's observed entry. Shutdown, obsolete work and ambiguous/dispatched
    /// cancellation keep the conservative reservation and drop transient work.
    func settleInterruptedClassifications(platformID: String, items: [NativeVideoTagsBatchItem],
                                           context: ClassificationRecoveryContext,
                                           undispatchedCancellation: Bool = false) {
        let canResume = undispatchedCancellation && !isShuttingDown && !Task.isCancelled
            && context == classificationRecoveryContext(platformID: platformID)
        var restoredProof = false
        for item in items {
            let key = Self.inFlightKey(platformID, item.entryID)
            guard var pending = pendingCloudClassifications[key], pending.context == context else { continue }
            if canResume, var historical = failedCloudClassifications[key] {
                historical.item = pending.item
                historical.retryWithoutDispatch = true
                historical.retryWhenSeen = false
                failedCloudClassifications[key] = historical
                pending.nextAttemptAt = Date().addingTimeInterval(ChatGPTRecoveryPending.delay(attempt: pending.failures))
                pendingCloudClassifications[key] = pending
                restoredProof = true
            } else {
                pendingCloudClassifications.removeValue(forKey: key)
            }
        }
        if restoredProof { persistFailedClassifications() }
        schedulePendingClassificationRecovery()
    }

    func runActiveVideoClassification(platformID: String, item: NativeVideoTagsBatchItem) async -> VideoTagsProjection? {
        guard !isShuttingDown, !Task.isCancelled else { return nil }
        let key = Self.inFlightKey(platformID, item.entryID)
        if queuedClassificationContexts[key] == nil {
            queuedClassificationContexts[key] = classificationRecoveryContext(platformID: platformID)
        }
        let operation = Task<VideoTagsProjection?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.resolveClassificationChunk(platformID: platformID, [item])[item.entryID]
        }
        activeClassificationTasks[key] = operation
        defer { activeClassificationTasks.removeValue(forKey: key) }
        return await withTaskCancellationHandler(operation: { await operation.value }, onCancel: { operation.cancel() })
    }

    /// Called on local state/account changes and again before each timer drain.
    /// Saved eligibility survives, but obsolete observed work is never dispatched.
    func reconcilePendingClassifications() {
        for (key, task) in activeClassificationTasks {
            let platform = key.split(separator: "\u{1F}", maxSplits: 1).first.map(String.init) ?? ""
            if queuedClassificationContexts[key] != classificationRecoveryContext(platformID: platform) { task.cancel() }
        }
        let obsolete = pendingCloudClassifications.filter { !canRecoverClassification($0.value) }.map(\.key)
        for key in obsolete { pendingCloudClassifications.removeValue(forKey: key) }
        schedulePendingClassificationRecovery()
    }

    /// A genuine connection/settings recovery can make the last wait obsolete.
    /// Wake only this process's observed work; the account client still enforces
    /// any provider cooldown before dispatch. Ordinary status polls do not call it.
    func wakePendingClassificationRecovery() {
        guard !isShuttingDown else { return }
        reconcilePendingClassifications()
        let now = Date()
        for key in Array(pendingCloudClassifications.keys) {
            guard pendingCloudClassifications[key]?.nextAttemptAt != nil,
                  !inFlightVideoClassifications.contains(key) else { continue }
            pendingCloudClassifications[key]?.nextAttemptAt = now
        }
        schedulePendingClassificationRecovery()
    }

    func stopPendingClassificationRecovery() {
        classificationRecoveryTask?.cancel()
        classificationRecoveryTask = nil
        classificationRecoveryDeadline = nil
        classificationRecoveryTimerID = UUID()
        pendingCloudClassifications.removeAll()
    }

    func schedulePendingClassificationRecovery() {
        let next = isShuttingDown ? nil : pendingCloudClassifications.compactMap { key, pending in
            inFlightVideoClassifications.contains(key) ? nil : pending.nextAttemptAt
        }.min()
        if next == classificationRecoveryDeadline { return }
        classificationRecoveryTask?.cancel()
        classificationRecoveryTask = nil
        classificationRecoveryDeadline = next
        let timerID = UUID()
        classificationRecoveryTimerID = timerID
        guard let next else { return }
        // Very distant provider reset dates cannot overflow nanoseconds. An
        // early daily wake simply rechecks the still-pending deadline.
        let delay = min(max(0, next.timeIntervalSinceNow), 86_400)
        classificationRecoveryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard let self, !self.isShuttingDown, !Task.isCancelled,
                  self.classificationRecoveryTimerID == timerID else { return }
            self.classificationRecoveryTask = nil
            self.classificationRecoveryDeadline = nil
            self.runPendingClassificationRecovery()
        }
    }

    func runPendingClassificationRecovery(now: Date = Date()) {
        guard !isShuttingDown else { return }
        reconcilePendingClassifications()
        let due = pendingCloudClassifications.filter { key, pending in
            !inFlightVideoClassifications.contains(key) && pending.nextAttemptAt.map { $0 <= now } == true
        }.map(\.key).sorted()
        var ready: [String: [NativeVideoTagsBatchItem]] = [:]
        var reservations: [String: NativeVideoTagsBatchItem] = [:]
        for key in due {
            guard let pending = pendingCloudClassifications[key], canRecoverClassification(pending) else { continue }
            let item = pending.item
            if let cached = coordinator?.cachedVideoTags(platformID: pending.platform, entryID: item.entryID,
                input: .init(title: item.title, summary: item.summary, text: item.text,
                             entryID: item.entryID, creatorID: item.creatorID, entryType: item.entryType)) {
                pendingCloudClassifications.removeValue(forKey: key)
                retireDurablyResolvedFailure(platformID: pending.platform, entryID: item.entryID)
                clearClassificationIssue(for: key)
                broadcastResolvedVideoTags(platformID: pending.platform, entryID: item.entryID, projection: cached)
                continue
            }
            guard let failure = failedCloudClassifications[key],
                  canRetryAutomatically(failure) else {
                pendingCloudClassifications.removeValue(forKey: key)
                continue
            }
            reservations[key] = item
        }
        let admitted = reserveClassificationRetries(reservations)
        for key in due {
            guard let item = reservations[key], var pending = pendingCloudClassifications[key] else { continue }
            guard admitted else {
                pending.failures = min(pending.failures + 1, 5)
                pending.nextAttemptAt = Date().addingTimeInterval(ChatGPTRecoveryPending.delay(attempt: pending.failures))
                pendingCloudClassifications[key] = pending
                continue
            }
            pending.nextAttemptAt = nil
            pendingCloudClassifications[key] = pending
            ready[pending.platform, default: []].append(item)
        }
        for platform in ready.keys.sorted() {
            let items = ready[platform] ?? []
            queueVideoClassification(platformID: platform, items: items)
            // Cards stop polling after a failure notice. Push the
            // transition back to Tagging only after admission to the queue.
            let resumed = items.compactMap { item -> String? in
                let key = Self.inFlightKey(platform, item.entryID)
                guard inFlightVideoClassifications.contains(key),
                      failedCloudClassifications[key]?.showsRecoveryReason == true else { return nil }
                return item.entryID
            }
            if !resumed.isEmpty { broadcastRetryingVideoTags(platformID: platform, entryIDs: resumed) }
        }
        schedulePendingClassificationRecovery()
    }
}
