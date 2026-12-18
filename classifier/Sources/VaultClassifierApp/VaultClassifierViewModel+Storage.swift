import Foundation
import VaultClassifierCore

@MainActor
extension VaultClassifierViewModel {
    /// Enqueue synchronously with the accepted edit, so an older unstructured
    /// setter cannot overtake Discard. The chain finishes local actor setters
    /// only; it does not replay requests or rewrite any usage ledger.
    @discardableResult
    func applyClientSettings(wakeRecovery: Bool = false) -> Task<Void, Never> {
        // A subsequent autosave can supersede the cap setter before it runs.
        // Carry the wake through to the last applied settings revision.
        if wakeRecovery { clientSettingsWakePending = true }
        clientSettingsRevision &+= 1
        let revision = clientSettingsRevision
        let previous = clientSettingsTask
        let settings = coordinator?.snapshot().settings
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, !self.isShuttingDown, self.clientSettingsRevision == revision,
                  let settings else { return }
            await self.chatGPTClient?.setDailyRequestLimit(settings.chatGPTDailyRequestLimit)
            await self.chatGPTClient?.setMaximumConcurrentClassifications(settings.maximumConcurrentTaggingRequests)
            await self.apiKeyClassificationClient?.setMaximumConcurrentClassifications(settings.maximumConcurrentTaggingRequests)
            if self.clientSettingsWakePending, !self.isShuttingDown, self.clientSettingsRevision == revision {
                await self.refreshChatGPTStatus()
                guard !self.isShuttingDown, self.clientSettingsRevision == revision else { return }
                self.clientSettingsWakePending = false
                self.wakePendingClassificationRecovery()
            }
        }
        clientSettingsTask = task
        return task
    }

    func installStorageObservation() {
        guard let coordinator else { return }
        if let storagePublicationObserver { NotificationCenter.default.removeObserver(storagePublicationObserver) }
        let url = coordinator.publicationURL
        storagePublicationObserver = NotificationCenter.default.addObserver(
            forName: LocalStateFile.publicationDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard notification.object as? URL == url else { return }
            Task { @MainActor [weak self] in self?.refreshStoragePublicationStatus() }
        }
        refreshStoragePublicationStatus()
    }

    func refreshStoragePublicationStatus() {
        storagePublicationStatus = coordinator?.publicationStatus
        if storagePublicationStatus == nil || storageActionIssueGeneration != storagePublicationStatus?.generation {
            clearStorageActionIssue()
        }
        retireDurablyResolvedFailures()
        onStorageStateChange?()
        onWebStateChange?()
    }

    var storageSnapshot: [String: Any] {
        let status = coordinator?.publicationStatus
        let actionIssue = status?.generation == storageActionIssueGeneration ? storageActionIssue : nil
        return ["hasUnsavedChanges": status != nil,
                "phase": status?.phase.rawValue ?? "saved",
                "generation": status.map { $0.generation as Any } ?? NSNull(),
                "issue": status?.issue ?? NSNull(),
                "actionIssue": actionIssue ?? NSNull()]
    }

    private func clearStorageActionIssue() {
        if let storageActionIssue, issue == storageActionIssue { issue = nil }
        storageActionIssue = nil
        storageActionIssueGeneration = nil
    }

    @discardableResult
    func retryStoragePublication(generation: UInt64) -> Bool {
        let accepted = coordinator?.retryPendingPublication(generation: generation) == true
        if accepted { clearStorageActionIssue() }
        refreshStoragePublicationStatus()
        return accepted
    }

    @discardableResult
    func discardStoragePublication(generation: UInt64) async -> Bool {
        guard let coordinator else { return false }
        do {
            // Repairing a partially published collection can touch day files.
            // Keep that bounded local work off the UI thread.
            let discarded = try await Task.detached {
                try coordinator.discardPendingPublication(generation: generation)
            }.value
            if discarded {
                clientSettingsWakePending = false
                stopPendingClassificationRecovery()
                refreshLocalState()
                loadBackupConfiguration(from: coordinator.snapshot().backupConfiguration)
                await applyClientSettings().value
            }
            refreshStoragePublicationStatus()
            return discarded
        } catch {
            issue = error.localizedDescription
            storageActionIssue = error.localizedDescription
            storageActionIssueGeneration = generation
            refreshStoragePublicationStatus()
            return false
        }
    }

    /// A result in session memory cannot retire the conservative saved request
    /// reservation. Discard may still remove that result from the active state.
    @discardableResult
    func retireDurablyResolvedFailure(platformID: String, entryID: String, persist: Bool = true) -> Bool {
        let key = Self.inFlightKey(platformID, entryID)
        guard let failure = failedCloudClassifications[key], let coordinator else { return false }
        let item = failure.item
        guard coordinator.cachedVideoTags(platformID: platformID, entryID: entryID,
            input: .init(title: item.title, summary: item.summary, text: item.text,
                         entryID: item.entryID, creatorID: item.creatorID, entryType: item.entryType)) != nil else { return false }
        let currentRows = coordinator.snapshot().workspaceCatalog.videoClassifications.filter {
            $0.platformID == platformID && $0.entryID == entryID
        }
        guard !currentRows.isEmpty, currentRows.allSatisfy(coordinator.isVideoClassificationPublished) else { return false }
        failedCloudClassifications.removeValue(forKey: key)
        if persist, !persistFailedClassifications() {
            failedCloudClassifications[key] = failure
            return false
        }
        return true
    }

    func retireDurablyResolvedFailures() {
        guard !failedCloudClassifications.isEmpty, let coordinator else { return }
        let original = failedCloudClassifications
        var changed = false
        let candidates = ClassificationFailureStore.CacheCandidates(coordinator)
        for (key, failure) in original where candidates.mayMatch(key, failure.item) {
            changed = retireDurablyResolvedFailure(platformID: failure.platform,
                entryID: failure.item.entryID, persist: false) || changed
        }
        if changed, !persistFailedClassifications() { failedCloudClassifications = original }
    }

    func storageGeneration(_ data: [String: Any]) throws -> UInt64 {
        guard let number = data["generation"] as? NSNumber,
              number.doubleValue >= 0, number.doubleValue < Double(UInt64.max),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else {
            throw WebBridgeInputError.invalidChoice("unsaved changes")
        }
        return number.uint64Value
    }
}
