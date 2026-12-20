import Foundation

// Ties the pieces together for one video: read the derived creator prior +
// matched knowledge from the catalog, assemble the prompt, run the selected
// AI model, map the model's readable tag names back to tag ids, and produce a
// `VideoClassification`. Storage (upsert + histogram update) is the caller's
// step, so this stays a pure transform and is easy to test with the stub LLM.

public struct VideoClassificationPipeline: Sendable {
    public let llm: any ClassificationEngine
    /// Upper bound on tags per video. The engine now emits up to this many names
    /// (grammar-bounded), so it is a real knob — but see `secondaryConfidenceFloor`:
    /// only the top tag is unconditional; additional tags must clear the floor, so
    /// a single-topic video still resolves to one tag even at a high cap.
    public let maximumTags: Int
    /// Legacy fixture-only count control. Active cloud requests use zero here.
    public let minimumTags: Int
    /// A secondary (non-top) tag is kept only when its confidence is at least this.
    /// Ungated multi-tag floods low-confidence guesses (eval 2026-09-16: at cap 3,
    /// micro-precision 0.56→0.21, exact-set 57%→24%); gating the extras at the
    /// policy's own block floor keeps genuine multi-topic recall without that
    /// precision collapse. The top tag is always kept (single-tag behavior is
    /// exactly preserved at cap 1, or when no secondary clears the floor).
    public let secondaryConfidenceFloor: Int
    /// When set, every tag (including the first) must meet this evidence grade.
    /// Count controls above remain only for dormant local-model fixtures.
    public let minimumConfidence: Int?
    public let promptVersion: String
    /// Controlled evaluation switch. Correction examples remain dormant until
    /// they show a clear benefit with real human corrections.
    public let useCorrectionExamples: Bool

    public init(
        llm: any ClassificationEngine,
        maximumTags: Int = 5,
        minimumTags: Int = 0,
        secondaryConfidenceFloor: Int = 4,
        minimumConfidence: Int? = nil,
        // p2 = bare tag-name reply, confidence derived from token odds (2026-09-21).
        // Cached p1 rows stay valid: the currency check matches the model file only.
        // p4 = researched creator sentence on the creator line, single pass (2026-09-22).
        promptVersion: String = "p5",
        useCorrectionExamples: Bool = false
    ) {
        self.llm = llm
        self.maximumTags = maximumTags
        self.minimumTags = TagBounds(minimum: minimumTags, maximum: maximumTags).minimum
        self.secondaryConfidenceFloor = secondaryConfidenceFloor
        self.minimumConfidence = minimumConfidence.flatMap { (1...5).contains($0) ? $0 : nil }
        self.promptVersion = promptVersion
        self.useCorrectionExamples = useCorrectionExamples
    }

    /// One video's evidence for a batched classification.
    public struct Input: Sendable {
        public let title: String
        public let summary: String?
        public let text: String?
        public let entryID: String
        public let creatorID: String
        public let entryType: String?
        /// In-memory evidence only. Never part of a collected or classified row.
        public let imageJPEGs: [Data]
        public let requiresImage: Bool

        public init(title: String, summary: String? = nil, text: String? = nil, entryID: String,
                    creatorID: String, entryType: String? = nil, imageJPEGs: [Data] = [], requiresImage: Bool = false) {
            self.title = title
            self.summary = summary
            self.text = text
            self.entryID = entryID
            self.creatorID = creatorID
            self.entryType = entryType
            self.imageJPEGs = imageJPEGs
            self.requiresImage = requiresImage
        }
    }

    /// Single-video convenience: a batch of one, so there is exactly one code path.
    public func classify(
        title: String,
        summary: String? = nil,
        text: String? = nil,
        entryID: String,
        creatorID: String,
        platformID: String,
        classifierType: ClassifierTypeAsset,
        tree: TagTreeAsset,
        catalog: WorkspaceCatalog,
        houseRules: String? = nil,
        extraTagMinimumOdds: Double? = nil
    ) async throws -> VideoClassification {
        try await classifyBatch(
            [Input(title: title, summary: summary, text: text, entryID: entryID, creatorID: creatorID)],
            platformID: platformID, classifierType: classifierType, tree: tree, catalog: catalog,
            houseRules: houseRules, extraTagMinimumOdds: extraTagMinimumOdds
        )[0]
    }

    /// Classifies a screenful of videos against one classifier type. All primary
    /// decodes go to the engine as ONE batch (`classifyAll` → a multi-sequence pass
    /// on engines that support it; LATENCY-REFINEMENT Phase 1) — one pass per video;
    /// a researched creator's one-sentence description rides on the creator line.
    /// Results are positional. Note: videos in one batch do not see each
    /// other in the creator prior (it reflects the catalog before the batch).
    public func classifyBatch(
        _ inputs: [Input],
        platformID: String,
        classifierType: ClassifierTypeAsset,
        tree: TagTreeAsset,
        catalog: WorkspaceCatalog,
        houseRules: String? = nil,
        extraTagMinimumOdds: Double? = nil
    ) async throws -> [VideoClassification] {
        guard !inputs.isEmpty else { return [] }
        let inputs = inputs.map { $0.prepared(for: classifierType, platformID: platformID) }
        let timing = ProcessInfo.processInfo.environment["VAULT_DECODE_TIMING"] == "1"
        let tStart = DispatchTime.now()
        // Evidence gathering is shared with `primaryPromptParts`, so the
        // evaluation harness sees the same prompt as live classification.
        let corrections = useCorrectionExamples ? CorrectionExampleSelector(
            catalog: catalog, classifierType: classifierType, platformID: platformID, tree: tree) : nil
        let evidence = inputs.map { input in
            gatherEvidence(
                title: input.title, entryID: input.entryID, creatorID: input.creatorID, platformID: platformID,
                classifierType: classifierType, tree: tree,
                catalog: catalog, corrections: corrections
            )
        }
        func parts(_ index: Int) -> ClassificationPromptParts {
            ClassificationPromptAssembler.assemble(
                tree: tree, houseRules: houseRules, maximumTags: maximumTags, minimumTags: minimumTags,
                minimumConfidence: minimumConfidence,
                title: inputs[index].title, summary: inputs[index].summary, text: inputs[index].text,
                creatorPrior: evidence[index].creatorPrior, creatorVideoCount: evidence[index].creatorVideoCount,
                correctionExamples: evidence[index].correctionExamples, isPost: inputs[index].isPost
            )
        }
        let creatorNames = inputs.map { input in
            catalog.datasets.lazy.flatMap(\.collectedEntries).first {
                $0.platformID == platformID && $0.entryID == input.entryID
            }?.creatorName
        }
        func request(_ index: Int, _ parts: ClassificationPromptParts) -> LLMClassificationRequest {
            return LLMClassificationRequest(
                staticPrefix: parts.staticPrefix, dynamicSuffix: parts.dynamicSuffix,
                allowedTagNames: parts.allowedTagNames, maximumTags: maximumTags, minimumTags: minimumTags,
                minimumConfidence: minimumConfidence,
                extraTagMinimumOdds: extraTagMinimumOdds,
                creatorIdentity: creatorNames[index]?.isEmpty == false ? creatorNames[index] : inputs[index].creatorID,
                imageJPEGs: inputs[index].imageJPEGs, requiresImage: inputs[index].requiresImage
            )
        }

        // Primary decode: each video's own content plus any matched term
        // knowledge and the matching creator description.
        let primaryParts = inputs.indices.map { parts($0) }
        let tAssembled = DispatchTime.now()
        let requests = primaryParts.enumerated().map { request($0.offset, $0.element) }
        try ClassificationDispatchGuard.checkCancellation()
        let primaryResults = try await llm.classifyAll(requests)
        if timing {
            let ms = { (a: DispatchTime, b: DispatchTime) in Double(b.uptimeNanoseconds - a.uptimeNanoseconds) / 1_000_000 }
            FileHandle.standardError.write(Data(String(
                format: "[pipeline-timing] videos=%d  evidence+assemble=%.0f  classifyAll=%.0fms\n",
                inputs.count, ms(tStart, tAssembled), ms(tAssembled, DispatchTime.now())).utf8))
        }
        let tags = zip(primaryResults, primaryParts).map { scoredTags(from: $0, parts: $1) }
        // ONE pass per video. The creator's stored sentence rides on the creator
        // line above; the former second decode over weak videos (full description,
        // a whole extra video's time) was measured worse than this on 450 videos.

        return inputs.indices.map { index in
            VideoClassification(
                classifierTypeID: classifierType.id,
                platformID: platformID,
                entryID: inputs[index].entryID,
                creatorID: inputs[index].creatorID,
                treeID: tree.id,
                treeRevision: tree.revision,
                tags: tags[index],
                inputFingerprint: CloudClassificationCurrency.input(
                    title: inputs[index].title, summary: inputs[index].summary, text: inputs[index].text, creatorID: inputs[index].creatorID,
                    creatorName: creatorNames[index],
                    imageCount: inputs[index].imageJPEGs.count),
                source: .model,
                modelVersion: "\(llm.modelVersion)+\(promptVersion)"
            )
        }
    }

    /// The creator prior and relevant human corrections for one video. Both
    /// decode and the prompt preview use this path.
    private func gatherEvidence(
        title: String,
        entryID: String,
        creatorID: String,
        platformID: String,
        classifierType: ClassifierTypeAsset,
        tree: TagTreeAsset,
        catalog: WorkspaceCatalog,
        corrections: CorrectionExampleSelector?
    ) -> (creatorPrior: [CreatorPriorTag], creatorVideoCount: Int, correctionExamples: [CorrectionPromptExample]) {
        let nameByID = Dictionary(tree.nodes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

        // Derived creator prior: how often THIS creator's already-classified
        // videos carry each tag (share of videoCount). A consistent creator is a
        // strong prior for an otherwise-ambiguous title; the assembler frames it.
        var creatorPrior: [CreatorPriorTag] = []
        var creatorVideoCount = 0
        if let histogram = catalog.creatorHistogram(classifierTypeID: classifierType.id, platformID: platformID, creatorID: creatorID), histogram.videoCount > 0 {
            creatorVideoCount = histogram.videoCount
            creatorPrior = histogram.stats
                .compactMap { tagID, stat -> CreatorPriorTag? in
                    guard let name = nameByID[tagID] else { return nil }
                    return CreatorPriorTag(tagName: name, count: stat.count, share: Double(stat.count) / Double(histogram.videoCount),
                                           averageConfidence: stat.averageConfidence, confidenceStdev: stat.confidenceStdev)
                }
                .sorted { $0.share == $1.share ? $0.tagName < $1.tagName : $0.share > $1.share }
        }

        return (creatorPrior, creatorVideoCount,
                corrections?.select(title: title, creatorID: creatorID, excluding: entryID) ?? [])
    }

    /// The exact prompt parts `classify`'s primary decode would build for one
    /// video. Exposed so the calibration eval (RESEARCH-REDESIGN Phase 0) can run
    /// `classifyWithModelConfidence` on the real production prompt without
    /// duplicating the evidence-gathering, and so both stay in lockstep.
    public func primaryPromptParts(
        title: String,
        summary: String? = nil,
        text: String? = nil,
        entryID: String,
        creatorID: String,
        platformID: String,
        classifierType: ClassifierTypeAsset,
        tree: TagTreeAsset,
        catalog: WorkspaceCatalog,
        houseRules: String? = nil
    ) -> ClassificationPromptParts {
        let corrections = useCorrectionExamples ? CorrectionExampleSelector(
            catalog: catalog, classifierType: classifierType, platformID: platformID, tree: tree) : nil
        let evidence = gatherEvidence(
            title: title, entryID: entryID, creatorID: creatorID, platformID: platformID,
            classifierType: classifierType, tree: tree, catalog: catalog, corrections: corrections
        )
        return ClassificationPromptAssembler.assemble(
            tree: tree,
            houseRules: houseRules,
            maximumTags: maximumTags,
            minimumTags: minimumTags,
            minimumConfidence: minimumConfidence,
            title: title,
            summary: summary,
            text: text,
            creatorPrior: evidence.creatorPrior,
            creatorVideoCount: evidence.creatorVideoCount,
            correctionExamples: evidence.correctionExamples
        )
    }

    /// Maps one engine result's readable tag names back to tree ids and applies
    /// the selected per-tag evidence threshold.
    private func scoredTags(from result: LLMClassificationResult, parts: ClassificationPromptParts) -> [ScoredTag] {
        // Map readable names back to tag ids; silently drop any name not in the
        // tree (a constrained decoder should prevent these, but a stub or a loose
        // runtime might not). Dedupe by id, keeping the highest confidence.
        var confidenceByTagID: [String: Int] = [:]
        for scored in result.tags {
            guard let tagID = parts.nameToTagID[scored.name] else { continue }
            confidenceByTagID[tagID] = max(confidenceByTagID[tagID] ?? 0, scored.confidence)
        }
        var scoredTags: [ScoredTag] = confidenceByTagID.map { tagID, confidence in
            ScoredTag(tagID: tagID, confidence: confidence)
        }
        scoredTags.sort { lhs, rhs in
            lhs.confidence == rhs.confidence ? lhs.tagID < rhs.tagID : lhs.confidence > rhs.confidence
        }
        if let minimumConfidence {
            return Array(scoredTags.filter { $0.confidence >= minimumConfidence }.prefix(maximumTags))
        }
        // Dormant local-model fixture: keep the top tag unconditionally (the primary decision — identical to
        // the former single-tag behavior); add further tags only when they clear
        // the secondary-confidence floor, so an over-eager multi-tag decode can't
        // flood a single-topic video with low-confidence guesses.
        let mustKeep = max(1, minimumTags)
        let gated = scoredTags.enumerated()
            .filter { $0.offset < mustKeep || $0.element.confidence >= secondaryConfidenceFloor }
            .map(\.element)
        return Array(gated.prefix(maximumTags))
    }
}
