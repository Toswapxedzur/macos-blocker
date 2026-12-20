import Foundation

// The classify path: cached projections, currency checks, batch classification against the resolved per-type engine, creator-research accumulation and tag projections.
// Split out of LocalStore.swift (CLASSIFIER-INDEPENDENCE §7, Phase 5):
// same type, same behaviour.
extension LocalClassifierCoordinator {
    private static func permitsKind(
        _ type: ClassifierTypeAsset, platformID: String, entryID: String, supplied: String?, catalog: WorkspaceCatalog
    ) -> Bool {
        guard platformID == "youtube" else { return true }
        let stored = collectedEntry(platformID: platformID, entryID: entryID, catalog: catalog)?.entryType
        // Collection and the observed card may disagree during navigation.
        // A disabled kind on either side wins. Legacy clients may omit it.
        let kinds = [stored, supplied].compactMap { $0 }.filter { ClassifierTypeAsset.youtubeEntryTypes.contains($0) }
        if entryID.hasPrefix("youtube:post:") { return type.enabledYouTubeEntryTypes.contains("post") }
        return (kinds.isEmpty ? ["video"] : kinds).allSatisfy(type.enabledYouTubeEntryTypes.contains)
    }

    private func checkDispatch(type: ClassifierTypeAsset, platformID: String, profile: APIKeyProviderProfile?,
                               entries: [(id: String, kind: String?)]) throws {
        try shutdownSignal.checkCancellation()
        try lock.withLock {
            let catalog = state.workspaceCatalog
            guard state.settings.classificationEnabled,
                  catalog.bindings.contains(where: { $0.id == platformID && $0.collectionEnabled }),
                  let current = catalog.classifierTypes.first(where: { $0.id == type.id }),
                  !current.isPaused, current.applicablePlatformIDs.contains(platformID),
                  type.treeID == current.treeID, type.treeRevision == current.treeRevision,
                  type.classificationProvider == current.classificationProvider,
                  type.apiKey == current.apiKey, type.chatGPT == current.chatGPT,
                  type.tagging == current.tagging,
                  type.enabledYouTubeEntryTypes == current.enabledYouTubeEntryTypes else { throw CancellationError() }
            if type.classificationProvider == .apiKey,
               profile != catalog.providerProfiles.first(where: { $0.id == type.apiKey.profileID }) {
                throw CancellationError()
            }
            for entry in entries {
                guard Self.permitsKind(current, platformID: platformID, entryID: entry.id, supplied: entry.kind, catalog: catalog),
                      catalog.videoClassification(classifierTypeID: type.id, platformID: platformID,
                                                  entryID: entry.id)?.source != .humanCorrected else { throw CancellationError() }
            }
        }
    }

    /// Controls new model work only. Existing classifications remain readable.
    public func permitsNewClassification(platformID: String, entryID: String, entryType: String?) -> Bool {
        lock.withLock {
            guard platformID == "youtube" else { return true }
            let catalog = state.workspaceCatalog
            guard let type = Self.orderedTypes(for: platformID, in: catalog).first else { return false }
            return Self.permitsKind(type, platformID: platformID, entryID: entryID, supplied: entryType, catalog: catalog)
        }
    }

    /// A disabled kind returns its last decided tags even if model settings have
    /// changed since that decision. Switching the kind off does not erase it.
    public func savedVideoTags(platformID: String, entryID: String) -> VideoTagsProjection? {
        lock.withLock {
            let catalog = state.workspaceCatalog
            let types = Self.orderedTypes(for: platformID, in: catalog)
            guard types.contains(where: {
                catalog.videoClassification(classifierTypeID: $0.id, platformID: platformID, entryID: entryID) != nil
            }) else { return nil }
            return Self.videoTagsProjection(entryID: entryID, platformID: platformID, types: types, catalog: catalog)
        }
    }

    public func cachedVideoTags(platformID: String, entryID: String, input: VideoClassificationPipeline.Input? = nil,
                                minimumImageCount: Int = 0) -> VideoTagsProjection? {
        lock.lock()
        defer { lock.unlock() }
        let catalog = state.workspaceCatalog
        let servingModelVersion = classificationEngine.modelVersion
        let types = Self.orderedTypes(for: platformID, in: catalog)
        guard !types.isEmpty else { return nil }
        // Only serve a cached projection when every stored classification for this
        // entry is still current for the model its type is configured to use. A
        // stale row (produced by the stub or a previously-selected model) is not
        // served, so the request falls through to a fresh classifyVideo. Human
        // corrections are always authoritative and never treated as stale.
        var sawClassification = false
        for type in types {
            guard let classification = catalog.videoClassification(
                classifierTypeID: type.id, platformID: platformID, entryID: entryID
            ) else { continue }
            sawClassification = true
            guard Self.isClassificationCurrent(classification, forType: type, servingModelVersion: servingModelVersion) else {
                return nil
            }
            // Browser tagging may arrive before collection updates the title.
            // Compare cloud rows with the actual request evidence when supplied.
            let entry = Self.collectedEntry(platformID: platformID, entryID: entryID, catalog: catalog)
            let observed = input ?? entry.map {
                VideoClassificationPipeline.Input(title: $0.title, summary: $0.summary, text: $0.text,
                    entryID: $0.entryID, creatorID: $0.creatorID, entryType: $0.entryType)
            }
            if classification.source != .humanCorrected {
                guard let observed, observed.entryID == entryID else { return nil }
                let item = observed.prepared(for: type, platformID: platformID)
                let fingerprint = CloudClassificationCurrency.input(title: item.title, summary: item.summary,
                    text: item.text, creatorID: item.creatorID, creatorName: entry?.creatorName)
                guard CloudClassificationCurrency.matches(classification.inputFingerprint,
                    textFingerprint: fingerprint, imageCount: max(minimumImageCount, item.imageJPEGs.count)) else { return nil }
            }
        }
        guard sawClassification else { return nil }
        return Self.videoTagsProjection(entryID: entryID, platformID: platformID, types: types, catalog: catalog)
    }

    /// Human corrections remain authoritative; automatic rows must match cloud settings.
    static func isClassificationCurrent(
        _ classification: VideoClassification,
        forType type: ClassifierTypeAsset,
        servingModelVersion: String
    ) -> Bool {
        if classification.source == .humanCorrected { return true }
        return classification.modelVersion == type.cloudModelVersion + "+p7"
            && classification.treeID == type.treeID
    }

    /// Single-video convenience: a batch of one (one code path).
    public func classifyVideo(
        platformID: String,
        entryID: String,
        creatorID: String,
        title: String,
        summary: String? = nil,
        text: String? = nil
    ) async throws -> VideoTagsProjection {
        try await classifyVideos(platformID: platformID, items: [
            .init(title: title, summary: summary, text: text, entryID: entryID, creatorID: creatorID)
        ])[entryID] ?? VideoTagsProjection(tags: [], predicted: false)
    }

    /// Classifies a screenful of videos for one platform. Per classifier type, every
    /// not-yet-corrected video goes to the engine as ONE batch (a multi-sequence
    /// decode on engines that support it — LATENCY-REFINEMENT Phase 1); state is
    /// saved once, then research is scheduled per video. Keyed by entry id.
    public func classifyVideos(
        platformID: String,
        items: [VideoClassificationPipeline.Input]
    ) async throws -> [String: VideoTagsProjection] {
        try shutdownSignal.checkCancellation()
        let snapshot = lock.withLock {
            (
                state.workspaceCatalog,
                classificationEngine,
                state.settings.classificationEnabled,
                cloudEngineResolver
            )
        }
        let (
            catalog, defaultLLM, classificationEnabled, cloudResolver
        ) = snapshot

        guard let binding = catalog.bindings.first(where: { $0.id == platformID }), binding.collectionEnabled else {
            throw PlatformCollectionError.disabled(platformID)
        }
        let types = classificationEnabled ? Self.orderedTypes(for: platformID, in: catalog).filter { !$0.isPaused } : []
        guard !types.isEmpty, !items.isEmpty else {
            return Dictionary(items.map { ($0.entryID, VideoTagsProjection(tags: [], predicted: false)) }, uniquingKeysWith: { first, _ in first })
        }

        var classifications: [VideoClassification] = []
        for type in types {
            try shutdownSignal.checkCancellation()
            guard enabledClassificationPlatformIDs().contains(platformID) else { break }
            guard let tree = catalog.trees.first(where: { $0.id == type.treeID }),
                  type.treeRevision == tree.revision else { continue }
            let settings = type.tagging
            var pending: [VideoClassificationPipeline.Input] = []
            for item in items {
                guard Self.permitsKind(type, platformID: platformID, entryID: item.entryID,
                                       supplied: item.entryType, catalog: catalog) else { continue }
                if item.requiresImage && (item.imageJPEGs.isEmpty || !settings.permitsImages(entryType: item.entryType)) {
                    continue
                }
                // Never resave a snapshot of a correction over a newer edit.
                if catalog.videoClassification(classifierTypeID: type.id, platformID: platformID,
                                               entryID: item.entryID)?.source == .humanCorrected { continue }
                pending.append(item)
            }
            guard !pending.isEmpty else { continue }

            let llm: any ClassificationEngine
            if let cloudResolver {
                if type.classificationProvider == .chatGPT { try type.chatGPT.validate() } else { try type.apiKey.validate() }
                llm = try await cloudResolver.resolveCloudEngine(for: type)
            } else {
                llm = defaultLLM // Explicit injection only; production default throws notConfigured.
            }
            try shutdownSignal.checkCancellation()
            let pipeline = VideoClassificationPipeline(
                llm: llm, maximumTags: tree.nodes.filter { !$0.isRetired }.count,
                minimumConfidence: settings.minimumConfidence, promptVersion: "p7")
            let trimmedRules = settings.houseRules.trimmingCharacters(in: .whitespacesAndNewlines)
            let typeHouseRules = trimmedRules.isEmpty ? nil : trimmedRules
            let entries = pending.map { (id: $0.entryID, kind: $0.entryType) }
            let profile = catalog.providerProfiles.first { $0.id == type.apiKey.profileID }
            let results = try await ClassificationDispatchGuard.$check.withValue({ [self] in
                try checkDispatch(type: type, platformID: platformID, profile: profile, entries: entries)
            }) {
                try await pipeline.classifyBatch(
                    pending,
                    platformID: platformID,
                    classifierType: type,
                    tree: tree,
                    catalog: catalog,
                    houseRules: typeHouseRules
                )
            }
            try shutdownSignal.checkCancellation()
            classifications.append(contentsOf: results)
        }

        let tPersist = DispatchTime.now()
        defer {
            if ProcessInfo.processInfo.environment["VAULT_DECODE_TIMING"] == "1" {
                FileHandle.standardError.write(Data(String(
                    format: "[classify-timing] videos=%d  persist+after=%.0fms\n", items.count,
                    Double(DispatchTime.now().uptimeNanoseconds - tPersist.uptimeNanoseconds) / 1_000_000).utf8))
            }
        }
        let saved = try lock.withLock { () -> WorkspaceCatalog in
            try shutdownSignal.checkCancellation()
            var next = state
            let activeIDs = next.settings.classificationEnabled
                ? Set(next.workspaceCatalog.classifierTypes.filter { !$0.isPaused }.map(\.id)) : []
            for classification in classifications where activeIDs.contains(classification.classifierTypeID) {
                if let original = catalog.classifierTypes.first(where: { $0.id == classification.classifierTypeID }),
                   let current = next.workspaceCatalog.classifierTypes.first(where: { $0.id == classification.classifierTypeID }),
                   (original.classificationProvider != current.classificationProvider
                    || original.chatGPT != current.chatGPT || original.apiKey != current.apiKey || original.tagging != current.tagging
                    || original.treeID != current.treeID || original.treeRevision != current.treeRevision
                    || original.enabledYouTubeEntryTypes != current.enabledYouTubeEntryTypes
                    || !current.applicablePlatformIDs.contains(platformID)) { throw CancellationError() }
                if next.workspaceCatalog.videoClassification(classifierTypeID: classification.classifierTypeID, platformID: classification.platformID, entryID: classification.entryID)?.source == .humanCorrected,
                   classification.source != .humanCorrected { continue }
                next.workspaceCatalog.upsertVideoClassification(classification)
            }
            try publishState(next)
            return next.workspaceCatalog
        }

        var projections: [String: VideoTagsProjection] = [:]
        for item in items {
            projections[item.entryID] = Self.videoTagsProjection(
                entryID: item.entryID, platformID: platformID, types: types, catalog: saved)
        }
        VaultDevLog.shared.log("classify", "videos", [
            "platform": platformID,
            "videos": "\(items.count)",
            "types": "\(types.count)",
            "classified": "\(classifications.count)",
            "tagged": "\(projections.values.filter { !$0.tags.isEmpty }.count)"
        ])
        return projections
    }

    /// The research settings a type runs with, or nil when it must not research.
    /// A type may switch itself off, but it can never switch itself on while the
    /// app-wide consent (the master gate) is off.

    /// The derived research urgency for a model classification (inverse of its
    /// mean confidence; a decline = 5): the per-video sample the creator
    /// accumulator averages.

    public static func orderedTypes(for platformID: String, in catalog: WorkspaceCatalog) -> [ClassifierTypeAsset] {
        catalog.classifierTypes
            .filter { $0.applicablePlatformIDs.contains(platformID) }
            .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    static func videoTagsProjection(
        entryID: String,
        platformID: String,
        types: [ClassifierTypeAsset],
        catalog: WorkspaceCatalog
    ) -> VideoTagsProjection {
        var tags: [TagNode] = []
        var confidenceByTagID: [String: Int] = [:]
        var seen = Set<String>()
        for type in types {
            guard let classification = catalog.videoClassification(
                classifierTypeID: type.id,
                platformID: platformID,
                entryID: entryID
            ), let tree = catalog.trees.first(where: { $0.id == type.treeID }),
               let taxonomy = try? tree.inferenceTaxonomy() else { continue }
            for scored in classification.tags {
                guard let node = taxonomy.nodes[scored.tagID], seen.insert(node.id).inserted else { continue }
                tags.append(node)
                confidenceByTagID[node.id] = scored.confidence
            }
        }
        return VideoTagsProjection(tags: tags, predicted: false, confidenceByTagID: confidenceByTagID)
    }
}
