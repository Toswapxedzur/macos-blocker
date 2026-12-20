#if canImport(AppKit)
import AppKit
#endif
import Foundation
import VaultClassifierCore
import VaultClassifierBridge
import VaultClassifierResearch

extension NativeVideoTagsBatchItem {
    var classificationInput: VideoClassificationPipeline.Input {
        .init(title: title, summary: summary, text: text, entryID: entryID, creatorID: creatorID,
              entryType: entryType, imageJPEGs: imageJPEGs ?? [], requiresImage: imageOnly == true)
    }

    // Apply the current local policy even to old or stale browser clients.
    func authorizedEvidence(platform: String, policy: NativeEvidencePolicy?) -> Self? {
        var item = self
        if policy?.permits(platform: platform, kind: entryType, entryID: entryID) != true {
            item.imageJPEGs = nil
        }
        if imageOnly == true && item.imageJPEGs?.isEmpty != false { return nil }
        let bounded = item.classificationInput.limitedPost(to: policy?.postWordLimit ?? 100)
        item.title = bounded.title
        item.text = bounded.text
        item.summary = bounded.summary
        return item
    }

    // Recycled cards can supply different resolutions of the same thumbnail.
    // Prefer the fuller set of attachments when a carousel loads in stages.
    func improves(on previous: Self) -> Bool {
        var old = previous, new = self
        old.imageJPEGs = nil
        new.imageJPEGs = nil
        return old != new || (imageJPEGs?.count ?? 0) > (previous.imageJPEGs?.count ?? 0)
    }
}

// The local-hub request path: decoding browser operations, the per-video classification queue and in-flight de-duplication, resolved-tag broadcasts and source-icon caching.
// Split out of VaultClassifierApp.swift (CLASSIFIER-INDEPENDENCE §7, Phase 5):
// same type, same behaviour — pinned by ViewModelCharacterizationTests.
@MainActor
extension VaultClassifierViewModel {
    static func evidencePolicy(platform: String, catalog: WorkspaceCatalog) -> NativeEvidencePolicy? {
        guard let type = LocalClassifierCoordinator.orderedTypes(for: platform, in: catalog).first,
              !type.isPaused else { return nil }
        return NativeEvidencePolicy(type, supportsImages:
            ClassificationImageSupport.supports(type, providerProfiles: catalog.providerProfiles))
    }

    func handleSharedHubRequest(_ request: SharedHubClient.Request) -> SharedHubClient.Reply {
        handleSharedHubRequestBody(request)
    }

    func perfLog(_ message: @autoclosure () -> String) {
        guard Self.perfEnabled else { return }
        let collected = localState?.workspaceCatalog.datasets.reduce(0) { $0 + $1.collectedEntries.count } ?? -1
        VaultDevLog.shared.log("perf", message(), ["collected": "\(collected)"])
    }

    /// Structured native-side event into the unified dev log.
    func devLog(_ event: String, _ fields: [String: String] = [:]) {
        VaultDevLog.shared.log("native", event, fields)
    }

    func perfMS(_ start: DispatchTime, _ end: DispatchTime = DispatchTime.now()) -> String {
        String(format: "%.1f", Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    /// Maps display tag nodes to the wire tag shape, dropping any whose colors do
    /// not normalize. The response struct additionally gates on a valid theme
    /// pair; keeping this mapping shared means the single and batch paths emit
    /// identical tags.
    static func nativeVideoTags(from tags: [TagNode], confidenceByTagID: [String: Int] = [:]) -> [NativeVideoTag] {
        tags.compactMap { tag in
            guard let lightColorHex = TagColorAssignment.normalizedHex(tag.lightColorHex),
                  let darkColorHex = TagColorAssignment.normalizedHex(tag.darkColorHex) else {
                return nil
            }
            return NativeVideoTag(
                id: tag.id,
                name: tag.name,
                lightColorHex: lightColorHex,
                darkColorHex: darkColorHex,
                confidence: confidenceByTagID[tag.id] ?? 0
            )
        }
    }

    /// Shorthand: map a projection to wire tags carrying their confidence.
    static func nativeVideoTags(from projection: VideoTagsProjection) -> [NativeVideoTag] {
        nativeVideoTags(from: projection.tags, confidenceByTagID: projection.confidenceByTagID)
    }

    static func inFlightKey(_ platformID: String, _ entryID: String) -> String {
        "\(platformID)\u{1F}\(entryID)"
    }

    func heldFailure(platformID: String, item: NativeVideoTagsBatchItem) -> FailedCloudClassification? {
        let key = Self.inFlightKey(platformID, item.entryID)
        if inFlightVideoClassifications.contains(key) { return nil }
        guard let failure = failedCloudClassifications[key] else { return nil }
        if coordinator?.cachedVideoTags(platformID: platformID, entryID: item.entryID,
            input: item.classificationInput) != nil {
            removePendingClassification(key)
            retireDurablyResolvedFailure(platformID: platformID, entryID: item.entryID)
            clearClassificationIssue(for: key)
            return nil
        }
        if let repair = failure.retryModelRepair {
            guard coordinator?.snapshot().workspaceCatalog.classifierTypes.contains(where: {
                $0.id == repair.classifierTypeID && $0.applicablePlatformIDs.contains(platformID)
                    && $0.cloudModelVersion == repair.modelVersion
            }) == true else { return failure }
        }
        if canRetryAutomatically(failure) {
            // Keep recovery scheduled even when the browser can explain the wait.
            var observed = item
            observed.newAppearance = nil
            observeRetryableFailure(platformID: platformID, item: observed)
            return failure.showsRecoveryReason ? failure : nil
        }
        // Explicit repair arms a known admission rejection for the next
        // browser lookup, including a still-mounted card in public 4.0.1.
        // Unknown outcomes continue to require a genuine new appearance.
        let repairedDenial = failure.code == .accessDenied && failure.deniedBeforeInference == true
        guard failure.retryWhenSeen == true, item.newAppearance == true || repairedDenial,
              failure.retryModelRepair != nil || usesOnlyChatGPT(platform: platformID)
                || failure.requiredImageCount > 0 else { return failure }
        return reserveClassificationRetries([key: item]) ? nil : failure
    }

    static func taggingFailureCode(_ error: Error) -> NativeVideoTagsFailureCode {
        if let failure = error as? ChatGPTClassificationFailure {
            return taggingFailureCode(failure.underlying)
        }
        if let pending = error as? ChatGPTRecoveryPending {
            return taggingFailureCode(pending.underlying)
        }
        if let failure = error as? ChatGPTProviderFailure {
            switch failure.kind {
            case .rateLimited: return .rateLimited
            case .usageLimit: return .limitReached
            case .signInRequired: return .signInRequired
            case .accessDenied: return .accessDenied
            case .requestRejected: return .requestRejected
            case .serviceUnavailable: return .serviceUnavailable
            }
        }
        if let failure = error as? CloudClassificationError {
            switch failure {
            case .usageLimit: return .limitReached
            case .signInRequired: return .signInRequired
            case .notConfigured, .searchUnavailable, .reasoningUnavailable: return .modelUnavailable
            case .invalidOutput: return .invalidResponse
            }
        }
        if let failure = error as? ChatGPTPlanError {
            switch failure {
            case .usageUnavailable: return .limitReached
            case .invalidAuthorization, .authorizationDeclined: return .signInRequired
            case .accountUnavailable: return .accessDenied
            case .invalidResponse, .incompleteStream, .responseTooLarge: return .invalidResponse
            case .transientResponse, .failedResponse: return .serviceUnavailable
            case .invalidRequest, .rejectedRequest: return .requestRejected
            }
        }
        if let providerFailure = error as? ProviderTestHTTPError,
           case let .status(status) = providerFailure {
            switch status {
            case 401, 402, 403: return .accessDenied
            case 429: return .rateLimited
            case 408: return .connectionIssue
            case 400..<500: return .requestRejected
            case 500..<600: return .serviceUnavailable
            default: return .taggingFailed
            }
        }
        if error is URLError { return .connectionIssue }
        return .taggingFailed
    }

    func queueVideoClassification(platformID: String, items: [NativeVideoTagsBatchItem]) {
        guard !isShuttingDown, let context = classificationRecoveryContext(platformID: platformID) else { return }
        reconcilePendingClassifications()
        var fresh: [NativeVideoTagsBatchItem] = []
        for var item in items {
            guard coordinator?.permitsNewClassification(platformID: platformID,
                entryID: item.entryID, entryType: item.entryType) == true else { continue }
            // Appearance authorizes release of a held failure, not a second
            // inference when otherwise identical evidence is already in flight.
            item.newAppearance = nil
            let key = Self.inFlightKey(platformID, item.entryID)
            if let prior = latestCloudClassificationInputs[key], latestCloudClassificationContexts[key] == context,
               !item.improves(on: prior) { item = prior }
            if var pending = pendingCloudClassifications[key] {
                if !item.improves(on: pending.item) { item = pending.item }
                pending.item = item
                pendingCloudClassifications[key] = pending
                if pending.nextAttemptAt != nil && !inFlightVideoClassifications.contains(key) { continue }
            }
            latestCloudClassificationInputs[key] = item
            latestCloudClassificationContexts[key] = context
            if inFlightVideoClassifications.insert(key).inserted {
                queuedClassificationContexts[key] = context
                fresh.append(item)
            }
        }
        guard !fresh.isEmpty else { return }
        // Hand the items to the coalescing queue at the engine boundary. Requests
        // arrive one card at a time; a short arrival window groups queue work,
        // while each item is classified and published independently.
        classificationCoalescer.enqueue(platformID: platformID, items: fresh)
    }

    /// Run up to the saved request limit and publish each result as it settles.
    /// A slow or failed item cannot hold back another item's pill.
    func classifyChunk(platformID: String, _ chunk: [NativeVideoTagsBatchItem]) async {
        await withTaskGroup(of: (NativeVideoTagsBatchItem, VideoTagsProjection?).self) { group in
            var next = 0
            func enqueue() {
                guard next < chunk.count else { return }
                let item = chunk[next]
                next += 1
                group.addTask { [weak self] in
                    let result = await self?.runActiveVideoClassification(platformID: platformID, item: item)
                    return (item, result)
                }
            }
            let limit = coordinator?.snapshot().settings.maximumConcurrentTaggingRequests ?? ClassifierSettings.defaultMaximumConcurrentTaggingRequests
            for _ in 0..<min(limit, chunk.count) { enqueue() }
            var active = min(limit, chunk.count)
            while let (item, projection) = await group.next() {
                active -= 1
                let key = Self.inFlightKey(platformID, item.entryID)
                inFlightVideoClassifications.remove(key)
                let queuedContext = queuedClassificationContexts.removeValue(forKey: key)
                let latest = latestCloudClassificationInputs.removeValue(forKey: key)
                let latestContext = latestCloudClassificationContexts.removeValue(forKey: key)
                let currentContext = classificationRecoveryContext(platformID: platformID)
                if isShuttingDown || Task.isCancelled {
                    removePendingClassification(key)
                } else if queuedContext != nil && queuedContext != currentContext {
                    if pendingCloudClassifications[key]?.context == queuedContext { removePendingClassification(key) }
                    // A browser observation made after the settings change is
                    // current work; the obsolete queued observation is dropped.
                    if let latest, currentContext != nil, latestContext == currentContext {
                        queueVideoClassification(platformID: platformID, items: [latest])
                    }
                } else if let latest, latest.improves(on: item), projection != nil {
                    queueVideoClassification(platformID: platformID, items: [latest])
                } else {
                    if let projection {
                        removePendingClassification(key)
                        retireDurablyResolvedFailure(platformID: platformID, entryID: item.entryID)
                        broadcastResolvedVideoTags(platformID: platformID, entryID: item.entryID, projection: projection)
                    } else if pendingCloudClassifications[key] != nil {
                        if let latest { pendingCloudClassifications[key]?.item = latest }
                        if let failure = failedCloudClassifications[key], failure.showsRecoveryReason {
                            broadcastFailedVideoTags(platformID: platformID, entryID: item.entryID, code: failure.code)
                        } else {
                            broadcastRetryingVideoTags(platformID: platformID, entryIDs: [item.entryID])
                        }
                    } else if let failure = failedCloudClassifications[key] {
                        // Better metadata arriving during a failed attempt must
                        // not turn a malformed answer into an immediate retry.
                        if let latest, latest != failure.item {
                            failedCloudClassifications[key]?.item = latest
                            persistFailedClassifications()
                        }
                        broadcastFailedVideoTags(platformID: platformID, entryID: item.entryID, code: failure.code)
                    }
                }
                schedulePendingClassificationRecovery()
                let currentLimit = coordinator?.snapshot().settings.maximumConcurrentTaggingRequests ?? limit
                if next < chunk.count && active < currentLimit { enqueue(); active += 1 }
            }
        }
        await refreshChatGPTStatus()
    }

    /// Resolves the chunk before delivery; retries and persisted model decisions
    /// still belong to the coordinator, while terminal replies are transient.
    func resolveClassificationChunk(platformID: String, _ chunk: [NativeVideoTagsBatchItem]) async -> [String: VideoTagsProjection] {
        guard !isShuttingDown, !Task.isCancelled, let coordinator,
              let context = classificationRecoveryContext(platformID: platformID) else { return [:] }
        // Recovery work can wait behind another group in the coalescer. Never
        // dispatch an old observation under newly changed group/model settings.
        guard chunk.allSatisfy({ item in
            let queued = queuedClassificationContexts[Self.inFlightKey(platformID, item.entryID)]
            return queued == nil || queued == context
        }) else { return [:] }
        let inputs = chunk.map(\.classificationInput)
        var projections: [String: VideoTagsProjection]
        do { projections = try await coordinator.classifyVideos(platformID: platformID, items: inputs) }
        catch {
            let cancelled = Self.classificationUnderlyingError(error) is CancellationError
            if cancelled || isShuttingDown || Task.isCancelled
                || context != classificationRecoveryContext(platformID: platformID) {
                settleInterruptedClassifications(platformID: platformID, items: chunk, context: context,
                    undispatchedCancellation: cancelled && (error as? ChatGPTClassificationFailure)?.dispatched == false)
                return [:]
            }
            projections = [:]
            for item in chunk {
                if let saved = coordinator.cachedVideoTags(platformID: platformID, entryID: item.entryID,
                    input: item.classificationInput) {
                    projections[item.entryID] = saved
                } else {
                    recordClassificationFailure(platformID: platformID, item: item, error: error, context: context)
                }
            }
            persistFailedClassifications()
            onWebStateChange?()
        }
        guard !isShuttingDown, !Task.isCancelled,
              context == classificationRecoveryContext(platformID: platformID) else {
            settleInterruptedClassifications(platformID: platformID, items: chunk, context: context)
            return [:]
        }
        for entryID in projections.keys {
            let key = Self.inFlightKey(platformID, entryID)
            removePendingClassification(key)
            clearClassificationIssue(for: key)
            retireDurablyResolvedFailure(platformID: platformID, entryID: entryID)
        }
        return projections
    }

    func broadcastResolvedVideoTags(platformID: String, entryID: String, projection: VideoTagsProjection) {
        guard !isShuttingDown, !Task.isCancelled, coordinator?.enabledClassificationPlatformIDs().contains(platformID) == true else { return }
        clearClassificationIssue(for: Self.inFlightKey(platformID, entryID))
        // The classifier only tags — it makes no block decision. The verdict is
        // the extension's job (its custom-rule engine reads these tags). So the
        // broadcast carries tags + confidence only; feed/page default to allow.
        let broadcast = NativeVideoTagsBroadcast(platformID: platformID, items: [NativeVideoTagsBatchResponseItem(
            entryID: entryID, tags: Self.nativeVideoTags(from: projection),
            predicted: projection.predicted, pending: false)])
        guard let encoded = try? JSONEncoder().encode(broadcast),
              let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return }
        sharedHubClient?.broadcast(operation: SharedBrowserBridgeOperation.videoTagsUpdatedBroadcast, body: object)
        devLog("video-tags-updated", ["platform": platformID, "entry": entryID, "tags": "\(projection.tags.count)"])
    }

    func broadcastFailedVideoTags(platformID: String, entryID: String, code: NativeVideoTagsFailureCode) {
        guard !isShuttingDown, coordinator?.enabledClassificationPlatformIDs().contains(platformID) == true else { return }
        let broadcast = NativeVideoTagsBroadcast(platformID: platformID, items: [NativeVideoTagsBatchResponseItem(
            entryID: entryID, tags: [], failureCode: code)])
        guard let encoded = try? JSONEncoder().encode(broadcast),
              let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return }
        sharedHubClient?.broadcast(operation: SharedBrowserBridgeOperation.videoTagsUpdatedBroadcast, body: object)
        devLog("video-tags-failed", ["platform": platformID, "entry": entryID, "reason": code.rawValue])
    }

    func broadcastRetryingVideoTags(platformID: String, entryIDs: [String]) {
        guard !isShuttingDown, coordinator?.enabledClassificationPlatformIDs().contains(platformID) == true else { return }
        for start in stride(from: 0, to: entryIDs.count, by: 32) {
            let broadcast = NativeVideoTagsBroadcast(platformID: platformID,
                items: entryIDs[start..<min(start + 32, entryIDs.count)].map {
                    NativeVideoTagsBatchResponseItem(entryID: $0, tags: [], pending: true)
                })
            guard let encoded = try? JSONEncoder().encode(broadcast),
                  let object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { continue }
            sharedHubClient?.broadcast(operation: SharedBrowserBridgeOperation.videoTagsUpdatedBroadcast, body: object)
        }
    }

    static func creatorEchoTag(creatorID: String) -> NativeVideoTag {
        // "youtube:handle:@name" → "@name"; fall back to the whole identifier.
        let name = creatorID.split(separator: ":").last.map(String.init) ?? creatorID
        return NativeVideoTag(
            id: "vault:test:\(name)",
            name: name,
            lightColorHex: Self.creatorEchoColors.light,
            darkColorHex: Self.creatorEchoColors.dark
        )
    }

    func handleSharedHubRequestBody(_ request: SharedHubClient.Request) -> SharedHubClient.Reply {
        do {
            guard !isShuttingDown, let coordinator else { return .failure("classifier-unavailable") }
            if request.operation != .collect && request.operation != .diagnostic {
                devLog("hub-op", ["op": request.operation.rawValue])
            }
            switch request.operation {
            case .bridgeInfo:
                _ = try JSONDecoder().decode(NativeBridgeInfoRequest.self, from: request.bodyData)
                return try sharedHubReply(NativeBridgeInfoResponse())
            case .collectionInfo:
                _ = try JSONDecoder().decode(NativeCollectionInfoRequest.self, from: request.bodyData)
                let catalog = coordinator.snapshot().workspaceCatalog
                let enabled = coordinator.enabledClassificationPlatformIDs()
                var policies = [String: NativeEvidencePolicy]()
                for platform in enabled {
                    policies[platform] = Self.evidencePolicy(platform: platform, catalog: catalog)
                }
                let response = NativeCollectionInfoResponse(
                    enabledPlatformIDs: coordinator.enabledCollectionPlatformIDs(),
                    classifierPlatformIDs: Array(Set(catalog.classifierTypes.flatMap(\.applicablePlatformIDs))),
                    taggingPlatformIDs: enabled,
                    developmentMode: VaultDevLog.shared.isEnabled, evidencePolicies: policies)
                collectionDiagnostics?.record(event: "collection-info-served", outcome: response.enabledPlatformIDs.isEmpty ? "disabled" : "enabled")
                return try sharedHubReply(response)
            case .diagnostic:
                let diagnostic = try JSONDecoder().decode(NativeCollectionDiagnosticRequest.self, from: request.bodyData)
                try diagnostic.validate()
                collectionDiagnostics?.record(
                    platformID: diagnostic.platformID,
                    event: diagnostic.event.rawValue,
                    detail: diagnostic.detail?.rawValue,
                    outcome: "received"
                )
                // Diagnostics are recorded to the local log, not the web
                // snapshot; pushing here would re-render the whole UI with an
                // unchanged payload.
                return try sharedHubReply(NativeCollectionDiagnosticResponse(accepted: true))
            case .collect:
                let request = try JSONDecoder().decode(NativeCollectionRequest.self, from: request.bodyData)
                collectionDiagnostics?.record(platformID: request.entry.platform, event: "collection-received", outcome: "received")
                let tStore = DispatchTime.now()
                let inserted = try coordinator.collectPlatformEntry(
                    request.entry,
                    firstObservedAtMilliseconds: request.firstObservedAtMilliseconds,
                    lastObservedAtMilliseconds: request.lastObservedAtMilliseconds,
                    observationCount: request.observationCount
                )
                cacheSourceIcon(from: request.entry)
                collectionDiagnostics?.record(platformID: request.entry.platform, event: "collection-stored", outcome: inserted ? "inserted" : "duplicate")
                // Browser collection bypasses WebKit actions, so publish the
                // freshly persisted catalog to the already-open app now.
                let tSnapshot = DispatchTime.now()
                refreshLocalState()
                let tPush = DispatchTime.now()
                onWebStateChange?()
                let tEnd = DispatchTime.now()
                perfLog("collect store=\(perfMS(tStore, tSnapshot)) snapshot=\(perfMS(tSnapshot, tPush)) push=\(perfMS(tPush, tEnd)) total=\(perfMS(tStore, tEnd))ms")
                return try sharedHubReply(NativeCollectionResponse(accepted: true, inserted: inserted))
            case .videoTags:
                let videoTags = try JSONDecoder().decode(NativeVideoTagsRequest.self, from: request.bodyData)
                try videoTags.validate()
                if Self.creatorEchoTestMode {
                    devLog("video-tags", ["platform": videoTags.platformID, "entry": videoTags.entryID, "outcome": "creator-echo"])
                    return try sharedHubReply(NativeVideoTagsResponse(
                        platformID: videoTags.platformID, entryID: videoTags.entryID,
                        tags: [Self.creatorEchoTag(creatorID: videoTags.creatorID)], predicted: false, pending: false))
                }
                guard coordinator.enabledClassificationPlatformIDs().contains(videoTags.platformID) else {
                    return try sharedHubReply(NativeVideoTagsResponse(
                        platformID: videoTags.platformID, entryID: videoTags.entryID, tags: [], predicted: false, pending: false))
                }
                if !coordinator.permitsNewClassification(platformID: videoTags.platformID, entryID: videoTags.entryID,
                    entryType: videoTags.entryType) {
                    let saved = coordinator.savedVideoTags(platformID: videoTags.platformID, entryID: videoTags.entryID)
                    return try sharedHubReply(NativeVideoTagsResponse(platformID: videoTags.platformID,
                        entryID: videoTags.entryID, tags: saved.map { Self.nativeVideoTags(from: $0) } ?? [],
                        predicted: saved?.predicted ?? false, pending: false, skipped: saved == nil))
                }
                guard let requestedItem = NativeVideoTagsBatchItem(
                    entryID: videoTags.entryID, creatorID: videoTags.creatorID,
                    title: videoTags.title, summary: videoTags.summary, text: videoTags.text,
                    entryType: videoTags.entryType, newAppearance: videoTags.newAppearance,
                    imageJPEGs: videoTags.imageJPEGs, imageOnly: videoTags.imageOnly
                ).authorizedEvidence(platform: videoTags.platformID, policy: Self.evidencePolicy(
                    platform: videoTags.platformID, catalog: coordinator.snapshot().workspaceCatalog)) else {
                    let saved = coordinator.savedVideoTags(platformID: videoTags.platformID, entryID: videoTags.entryID)
                    return try sharedHubReply(NativeVideoTagsResponse(platformID: videoTags.platformID,
                        entryID: videoTags.entryID, tags: saved.map { Self.nativeVideoTags(from: $0) } ?? [],
                        predicted: saved?.predicted ?? false, skipped: saved == nil))
                }
                if let failure = heldFailure(platformID: videoTags.platformID, item: requestedItem) {
                    return try sharedHubReply(NativeVideoTagsResponse(platformID: videoTags.platformID,
                        entryID: videoTags.entryID, tags: [], failureCode: failure.code))
                }
                if let cached = coordinator.cachedVideoTags(platformID: videoTags.platformID, entryID: videoTags.entryID,
                    input: requestedItem.classificationInput) {
                    devLog("video-tags", ["platform": videoTags.platformID, "entry": videoTags.entryID, "outcome": "cached", "tags": "\(cached.tags.count)"])
                    return try sharedHubReply(NativeVideoTagsResponse(
                        platformID: videoTags.platformID, entryID: videoTags.entryID,
                        tags: Self.nativeVideoTags(from: cached), predicted: cached.predicted, pending: false))
                }
                // No classifier type targets this platform → definitively empty, not
                // pending (avoids a stuck "Tagging" pill that re-requests forever).
                guard coordinator.hasClassifierTypes(platformID: videoTags.platformID) else {
                    devLog("video-tags", ["platform": videoTags.platformID, "entry": videoTags.entryID, "outcome": "empty-no-types"])
                    return try sharedHubReply(NativeVideoTagsResponse(
                        platformID: videoTags.platformID, entryID: videoTags.entryID, tags: [], predicted: false, pending: false))
                }
                devLog("video-tags", ["platform": videoTags.platformID, "entry": videoTags.entryID, "outcome": "queued-pending"])
                // Not classified yet: queue background classification and report
                // pending. The completed result is pushed to the browsers over the
                // hub, so the pill resolves without polling.
                queueVideoClassification(platformID: videoTags.platformID, items: [requestedItem])
                return try sharedHubReply(NativeVideoTagsResponse(
                    platformID: videoTags.platformID, entryID: videoTags.entryID, tags: [], predicted: false, pending: true))
            case .videoTagsBatch:
                let batch = try JSONDecoder().decode(NativeVideoTagsBatchRequest.self, from: request.bodyData)
                try batch.validate()
                if Self.creatorEchoTestMode {
                    devLog("video-tags-batch", ["platform": batch.platformID, "items": "\(batch.items.count)", "outcome": "creator-echo"])
                    return try sharedHubReply(NativeVideoTagsBatchResponse(
                        platformID: batch.platformID,
                        items: batch.items.map { item in
                            NativeVideoTagsBatchResponseItem(
                                entryID: item.entryID,
                                tags: [Self.creatorEchoTag(creatorID: item.creatorID)],
                                predicted: false, pending: false)
                        }))
                }
                guard coordinator.enabledClassificationPlatformIDs().contains(batch.platformID) else {
                    return try sharedHubReply(NativeVideoTagsBatchResponse(platformID: batch.platformID, items: batch.items.map {
                        NativeVideoTagsBatchResponseItem(entryID: $0.entryID, tags: [], predicted: false, pending: false)
                    }))
                }
                let platformHasTypes = coordinator.hasClassifierTypes(platformID: batch.platformID)
                var responses: [NativeVideoTagsBatchResponseItem] = []
                var pendingItems: [NativeVideoTagsBatchItem] = []
                var cachedCount = 0
                let policy = Self.evidencePolicy(platform: batch.platformID, catalog: coordinator.snapshot().workspaceCatalog)
                for original in batch.items {
                    guard let item = original.authorizedEvidence(platform: batch.platformID, policy: policy) else {
                        let saved = coordinator.savedVideoTags(platformID: batch.platformID, entryID: original.entryID)
                        responses.append(.init(entryID: original.entryID, tags: saved.map { Self.nativeVideoTags(from: $0) } ?? [],
                            predicted: saved?.predicted ?? false, skipped: saved == nil))
                        continue
                    }
                    if !coordinator.permitsNewClassification(platformID: batch.platformID, entryID: item.entryID,
                        entryType: item.entryType) {
                        let saved = coordinator.savedVideoTags(platformID: batch.platformID, entryID: item.entryID)
                        responses.append(NativeVideoTagsBatchResponseItem(entryID: item.entryID,
                            tags: saved.map { Self.nativeVideoTags(from: $0) } ?? [], predicted: saved?.predicted ?? false,
                            pending: false, skipped: saved == nil))
                    } else if let failure = heldFailure(platformID: batch.platformID, item: item) {
                        responses.append(NativeVideoTagsBatchResponseItem(entryID: item.entryID,
                            tags: [], failureCode: failure.code))
                    } else if let cached = coordinator.cachedVideoTags(platformID: batch.platformID, entryID: item.entryID,
                        input: item.classificationInput) {
                        cachedCount += 1
                        responses.append(NativeVideoTagsBatchResponseItem(
                            entryID: item.entryID, tags: Self.nativeVideoTags(from: cached), predicted: cached.predicted, pending: false))
                    } else if !platformHasTypes {
                        // No classifier type for this platform → definitively empty.
                        responses.append(NativeVideoTagsBatchResponseItem(entryID: item.entryID, tags: [], predicted: false, pending: false))
                    } else {
                        responses.append(NativeVideoTagsBatchResponseItem(entryID: item.entryID, tags: [], predicted: false, pending: true))
                        pendingItems.append(item)
                    }
                }
                devLog("video-tags-batch", ["platform": batch.platformID, "items": "\(batch.items.count)", "cached": "\(cachedCount)", "pending": "\(pendingItems.count)", "hasTypes": platformHasTypes ? "1" : "0"])
                if !pendingItems.isEmpty {
                    queueVideoClassification(platformID: batch.platformID, items: pendingItems)
                }
                return try sharedHubReply(NativeVideoTagsBatchResponse(platformID: batch.platformID, items: responses))
            case .classifierTaxonomy:
                let taxonomyRequest = try JSONDecoder().decode(NativeClassifierTaxonomyRequest.self, from: request.bodyData)
                try taxonomyRequest.validate()
                return try sharedHubReply(NativeClassifierTaxonomyResponse.page(taxonomy(platformID: taxonomyRequest.platformID), request: taxonomyRequest))
            case .submitCorrection:
                let correction = try JSONDecoder().decode(NativeSubmitCorrectionRequest.self, from: request.bodyData)
                try correction.validate()
                // The corrected set becomes authoritative; the reclassify callback
                // broadcasts the update to every connected browser's pill.
                let projection = try coordinator.submitCorrection(
                    classifierTypeID: correction.typeID,
                    platformID: correction.platformID,
                    entryID: correction.entryID,
                    correctTagIDs: correction.correctTagIDs
                )
                retireDurablyResolvedFailure(platformID: correction.platformID, entryID: correction.entryID)
                devLog("submit-correction", ["platform": correction.platformID, "entry": correction.entryID, "type": correction.typeID, "tags": "\(correction.correctTagIDs.count)"])
                refreshLocalState()
                onWebStateChange?()
                return try sharedHubReply(NativeSubmitCorrectionResponse(
                    platformID: correction.platformID, entryID: correction.entryID,
                    tags: Self.nativeVideoTags(from: projection.tags)))
            case .devLog:
                let entry = try JSONDecoder().decode(NativeDevLogRequest.self, from: request.bodyData)
                try entry.validate()
                VaultDevLog.shared.log(entry.layer, entry.event, entry.fields)
                return try sharedHubReply(NativeDevLogResponse(accepted: true))
            case .activityRecord, .activitySettings:
                // Activity ops belong to the hub host (Mac Vault owns the store),
                // never relayed to the classifier; reaching here means a misroute.
                return .failure("activity-not-handled-by-classifier")
            }
        } catch {
            collectionDiagnostics?.record(event: "request-rejected", outcome: "rejected")
            onWebStateChange?()
            return .failure(error.localizedDescription)
        }
    }

    func cacheSourceIcon(from entry: EntryEvidence) {
        guard case .string(let iconURL)? = entry.evidence.metadata["sourceIconURL"],
              SourceIconURLPolicy.isAccepted(platformID: entry.platform, value: iconURL) else {
            return
        }
        cacheSourceIcon(remoteURL: iconURL)
    }

    func cacheSourceIcon(remoteURL: String) {
        sourceIconCache?.cache(remoteURL: remoteURL) { [weak self] in
            Task { @MainActor [weak self] in self?.onWebStateChange?() }
        }
    }

    func sharedHubReply<Body: Encodable>(_ body: Body) throws -> SharedHubClient.Reply {
        let encoded = try JSONEncoder().encode(body)
        guard let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              SharedBrowserBridgeProtocol.isValidBody(object) else {
            return .failure("classifier-response-invalid")
        }
        return .success(object)
    }
}

extension VaultClassifierViewModel {
    /// A platform's classifier types and their tags (the in-page correction
    /// taxonomy and the editor's tag suggestions).
    /// Tags per watched key (see `VaultClassifierPage.watchedTags`). A watched
    /// key is `<platform>:<video id>`; the classifier stores the same video as
    /// platform `<platform>`, entry `<platform>:video:<video id>`. The tags are
    /// the ones the extension's pills show (every type for the platform, first
    /// type wins a shared tag).
    func watchedTags(keys: [String]) -> [String: [[String: String]]] {
        guard let coordinator, !keys.isEmpty else { return [:] }
        let catalog = coordinator.snapshot().workspaceCatalog
        var classifications: [String: VideoClassification] = [:]
        for classification in catalog.videoClassifications { classifications[classification.identityKey] = classification }
        var taxonomies: [String: Taxonomy] = [:]
        var result: [String: [[String: String]]] = [:]
        for key in keys {
            guard let (platformID, entryID) = Self.watchedEntry(key) else { continue }
            var tags: [[String: String]] = []
            var seen = Set<String>()
            for type in LocalClassifierCoordinator.orderedTypes(for: platformID, in: catalog) {
                guard let classification = classifications["\(type.id)\u{1F}\(platformID)\u{1F}\(entryID)"] else { continue }
                let taxonomy: Taxonomy
                if let known = taxonomies[type.treeID] { taxonomy = known } else {
                    guard let tree = catalog.trees.first(where: { $0.id == type.treeID }),
                          let built = try? tree.inferenceTaxonomy() else { continue }
                    taxonomies[type.treeID] = built
                    taxonomy = built
                }
                for scored in classification.tags {
                    guard let node = taxonomy.nodes[scored.tagID], seen.insert(node.id).inserted else { continue }
                    tags.append(["id": node.id, "name": node.name,
                                 "color": TagColorAssignment.normalizedHex(node.lightColorHex) ?? ""])
                }
            }
            if !tags.isEmpty { result[key] = tags }
        }
        return result
    }

    /// Each watched video's author as the classifier collected it: id, name
    /// and — once the classifier has downloaded it — the icon as a small PNG
    /// data URI. A watch page often carries no author icon, so the author's
    /// icon from any other collected video of theirs counts too. An icon not
    /// downloaded yet is asked for, for the next lookup.
    func watchedAuthors(keys: [String]) -> [String: [String: String]] {
        guard let coordinator, !keys.isEmpty else { return [:] }
        let catalog = coordinator.snapshot().workspaceCatalog
        let wanted = Set(keys.compactMap { Self.watchedEntry($0).map { "\($0.0)\u{1F}\($0.1)" } })
        var entries: [String: CollectedPlatformEntry] = [:]
        var iconURLs: [String: [String]] = [:]  // author id or alias → icon URLs seen
        for dataset in catalog.datasets {
            for entry in dataset.collectedEntries {
                let id = "\(entry.platformID)\u{1F}\(entry.entryID)"
                if wanted.contains(id), !entry.creatorName.isEmpty { entries[id] = entry }
                if let url = entry.sourceIconURL, SourceIconURLPolicy.isAccepted(platformID: entry.platformID, value: url) {
                    for author in [entry.creatorID] + entry.sourceAliases where !(iconURLs[author]?.contains(url) ?? false) {
                        iconURLs[author, default: []].append(url)
                    }
                }
            }
        }
        var result: [String: [String: String]] = [:]
        for key in keys {
            guard let (platformID, entryID) = Self.watchedEntry(key),
                  let entry = entries["\(platformID)\u{1F}\(entryID)"] else { continue }
            var author = ["id": entry.creatorID, "name": entry.creatorName]
            let candidates = ([entry.sourceIconURL].compactMap { $0 }
                .filter { SourceIconURLPolicy.isAccepted(platformID: platformID, value: $0) })
                + ([entry.creatorID] + entry.sourceAliases).flatMap { iconURLs[$0] ?? [] }
            if let icon = candidates.lazy.compactMap({ self.sourceIconDataURI(remoteURL: $0) }).first {
                author["icon"] = icon
            } else if let first = candidates.first {
                cacheSourceIcon(remoteURL: first)
            }
            result[key] = author
        }
        return result
    }

    /// "<platform>:<id>" → (platform, "<platform>:video:<id>").
    /// A watched key ("<platform>:<id>") → the classifier's (platform, entry):
    /// videos on YouTube and Bilibili, posts on Reddit, statuses on X — the
    /// platforms that classify. Others have no classifier entry.
    static func watchedEntry(_ key: String) -> (String, String)? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let platformID = String(key[..<colon])
        let kinds = ["youtube": "video", "bilibili": "video", "reddit": "post", "twitter": "status"]
        guard let kind = kinds[platformID] else { return nil }
        return (platformID, "\(platformID):\(kind):" + key[key.index(after: colon)...])
    }

    /// A downloaded source icon, shrunk to 64×64 pixels, as a JPEG data URI
    /// (a few KB; author icons are photos).
    func sourceIconDataURI(remoteURL: String) -> String? {
        sourceIconJPEG(remoteURL: remoteURL).map { "data:image/jpeg;base64," + $0.base64EncodedString() }
    }

    /// A downloaded source icon, shrunk to 64×64 pixels, as JPEG data.
    func sourceIconJPEG(remoteURL: String) -> Data? {
        #if os(Windows)
        guard let cache = sourceIconCache, let url = cache.cachedURL(for: remoteURL),
              let response = cache.response(for: url) else { return nil }
        return VaultPrivateFile.iconJPEG(response.data)
        #else
        guard let cache = sourceIconCache, let url = cache.cachedURL(for: remoteURL),
              let image = cache.response(for: url).flatMap({ NSImage(data: $0.data) }),
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ) else { return nil }
        rep.size = NSSize(width: 64, height: 64)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill()
        image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        #endif
    }

    func taxonomy(platformID: String) -> [NativeClassifierTypeTaxonomy] {
        guard let coordinator else { return [] }
        let catalog = coordinator.snapshot().workspaceCatalog
        let types = catalog.classifierTypes
            .filter { $0.applicablePlatformIDs.contains(platformID) }
            .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        return types
            .compactMap { type -> NativeClassifierTypeTaxonomy? in
                guard let tree = catalog.trees.first(where: {
                    $0.id == type.treeID && $0.revision == type.treeRevision
                }), let taxonomy = try? tree.inferenceTaxonomy() else { return nil }
                let tagNodes = taxonomy.predictableLeafIDs
                    .compactMap { taxonomy.nodes[$0] }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                let tags = NativeVideoTag.catalogAccepted(Self.nativeVideoTags(from: tagNodes))
                guard !tags.isEmpty else { return nil }
                return NativeClassifierTypeTaxonomy(typeID: type.id, name: type.name, tags: tags)
            }
    }
}
