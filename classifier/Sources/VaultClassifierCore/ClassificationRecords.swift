import Foundation

// Persisted per-item classification, knowledge and correction records.

// MARK: - Scored tag (discrete 1–5 confidence)

/// A predicted tag with clamped model-estimated confidence on a 1–5 scale.
public struct ScoredTag: Codable, Equatable, Sendable {
    public static let minConfidence = 1
    public static let maxConfidence = 5

    public var tagID: String
    public var confidence: Int

    public init(tagID: String, confidence: Int) {
        self.tagID = tagID
        self.confidence = Self.clamp(confidence)
    }

    public static func clamp(_ value: Int) -> Int {
        min(maxConfidence, max(minConfidence, value))
    }

    private enum CodingKeys: String, CodingKey { case tagID, confidence }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagID = try container.decode(String.self, forKey: .tagID)
        confidence = Self.clamp(try container.decodeIfPresent(Int.self, forKey: .confidence) ?? Self.minConfidence)
    }
}

// MARK: - Per-video classification (the primary label + decision cache)

/// How a video's tags were produced. Only `humanCorrected` is authoritative for
/// preference learning; `model` and `modelKnowledge` are the LLM's own calls.
public enum VideoClassificationSource: String, Codable, Sendable, CaseIterable {
    case model            // local LLM over the video's own evidence only
    case humanCorrected   // user confirmed/overrode
}

/// One video classified on its own evidence. This — not a creator decision — is
/// the primary label store and the per-video/​creator decision cache. A creator's
/// tags are *derived* from these (see `CreatorTagHistogram`); there is no creator
/// classification record in the new model.
public struct VideoClassification: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var classifierTypeID: String
    public var platformID: String
    public var entryID: String
    public var creatorID: String
    public var treeID: String
    public var treeRevision: Int
    /// Per-tag scored result (1–5 confidence).
    public var tags: [ScoredTag]
    /// Knowledge-map keys injected into the prompt that produced this result.
    public var inputFingerprint: String?
    public var source: VideoClassificationSource
    /// Model id + prompt/schema version, so stale results can be recomputed.
    public var modelVersion: String
    public var createdAtMilliseconds: Int64
    public var updatedAtMilliseconds: Int64

    public init(
        id: String = UUID().uuidString,
        classifierTypeID: String,
        platformID: String,
        entryID: String,
        creatorID: String,
        treeID: String,
        treeRevision: Int,
        tags: [ScoredTag],
        inputFingerprint: String? = nil,
        source: VideoClassificationSource,
        modelVersion: String,
        createdAtMilliseconds: Int64 = WorkspaceCatalog.now(),
        updatedAtMilliseconds: Int64 = WorkspaceCatalog.now()
    ) {
        self.id = id
        self.classifierTypeID = classifierTypeID
        self.platformID = platformID
        self.entryID = entryID
        self.creatorID = creatorID
        self.treeID = treeID
        self.treeRevision = treeRevision
        self.tags = tags
        self.inputFingerprint = inputFingerprint
        self.source = source
        self.modelVersion = modelVersion
        self.createdAtMilliseconds = createdAtMilliseconds
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    /// A classification is current per classifier type + platform + video.
    public var identityKey: String { "\(classifierTypeID)\u{1F}\(platformID)\u{1F}\(entryID)" }

    private enum CodingKeys: String, CodingKey {
        case id, classifierTypeID, platformID, entryID, creatorID, treeID,
             treeRevision, tags, inputFingerprint, source,
             modelVersion, createdAtMilliseconds, updatedAtMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        classifierTypeID = try container.decode(String.self, forKey: .classifierTypeID)
        platformID = try container.decode(String.self, forKey: .platformID)
        entryID = try container.decode(String.self, forKey: .entryID)
        creatorID = try container.decode(String.self, forKey: .creatorID)
        treeID = try container.decode(String.self, forKey: .treeID)
        treeRevision = try container.decode(Int.self, forKey: .treeRevision)
        tags = try container.decode([ScoredTag].self, forKey: .tags)
        // (Legacy `unknownTerms` key is intentionally ignored on decode — dropped in Phase 1.)
        inputFingerprint = try container.decodeIfPresent(String.self, forKey: .inputFingerprint)
        // Pre-retirement knowledge-assisted predictions were automatic too.
        let origin = try container.decode(String.self, forKey: .source)
        if origin == "modelKnowledge" { source = .model }
        else if let known = VideoClassificationSource(rawValue: origin) { source = known }
        else { throw StorageSchemaError.unsupported("classification source") }
        modelVersion = try container.decodeIfPresent(String.self, forKey: .modelVersion) ?? ""
        createdAtMilliseconds = try container.decode(Int64.self, forKey: .createdAtMilliseconds)
        updatedAtMilliseconds = try container.decode(Int64.self, forKey: .updatedAtMilliseconds)
    }
}


public struct CorrectionExample: Codable, Equatable, Sendable, Identifiable {
    public static let maximumTagIDs = 32
    public static let maximumNoteLength = 500

    public var id: String
    public var classifierTypeID: String
    public var platformID: String
    public var entryID: String
    public var creatorID: String
    public var title: String
    public var correctTagIDs: [String]
    public var note: String?
    public var createdAtMilliseconds: Int64

    public init(
        id: String = UUID().uuidString,
        classifierTypeID: String,
        platformID: String,
        entryID: String,
        creatorID: String,
        title: String,
        correctTagIDs: [String],
        note: String? = nil,
        createdAtMilliseconds: Int64 = WorkspaceCatalog.now()
    ) {
        self.id = id
        self.classifierTypeID = classifierTypeID
        self.platformID = platformID
        self.entryID = entryID
        self.creatorID = creatorID
        self.title = title
        self.correctTagIDs = Array(Array(Set(correctTagIDs)).sorted().prefix(Self.maximumTagIDs))
        self.note = note.map { String($0.prefix(Self.maximumNoteLength)) }
        self.createdAtMilliseconds = createdAtMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case id, classifierTypeID, platformID, entryID, creatorID, title,
             correctTagIDs, note, createdAtMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        classifierTypeID = try container.decode(String.self, forKey: .classifierTypeID)
        platformID = try container.decode(String.self, forKey: .platformID)
        entryID = try container.decodeIfPresent(String.self, forKey: .entryID) ?? ""
        creatorID = try container.decodeIfPresent(String.self, forKey: .creatorID) ?? ""
        title = try container.decode(String.self, forKey: .title)
        correctTagIDs = Array(Array(Set(try container.decodeIfPresent([String].self, forKey: .correctTagIDs) ?? [])).sorted().prefix(Self.maximumTagIDs))
        note = (try container.decodeIfPresent(String.self, forKey: .note)).map { String($0.prefix(Self.maximumNoteLength)) }
        createdAtMilliseconds = try container.decode(Int64.self, forKey: .createdAtMilliseconds)
    }
}

// MARK: - Derived creator tag histogram (view-history prior)

/// Running per-tag stats for one creator, aggregated from that creator's
/// `VideoClassification` rows (ALL of them — the mean naturally down-weights
/// weakly-tagged videos). This is the *derived* creator prior; there is no
/// creator classification. It is scoped to the user's view history and must be
/// presented to the model with that caveat.
public struct CreatorTagStat: Codable, Equatable, Sendable {
    public var count: Int
    public var confidenceSum: Int
    /// Sum of confidence² — lets us report a stdev without storing every value.
    /// Absent on histograms built before this field (defaults 0); stdev then
    /// reads 0 until the creator's next video re-accumulates it.
    public var confidenceSumOfSquares: Int

    public init(count: Int = 0, confidenceSum: Int = 0, confidenceSumOfSquares: Int = 0) {
        self.count = count
        self.confidenceSum = confidenceSum
        self.confidenceSumOfSquares = confidenceSumOfSquares
    }

    private enum CodingKeys: String, CodingKey { case count, confidenceSum, confidenceSumOfSquares }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        count = try c.decode(Int.self, forKey: .count)
        confidenceSum = try c.decode(Int.self, forKey: .confidenceSum)
        confidenceSumOfSquares = try c.decodeIfPresent(Int.self, forKey: .confidenceSumOfSquares) ?? 0
    }

    public var averageConfidence: Double {
        count > 0 ? Double(confidenceSum) / Double(count) : 0
    }

    /// Population stdev of the 1–5 confidences (0 when count < 2 or on legacy
    /// data lacking the sum-of-squares); variance clamped non-negative.
    public var confidenceStdev: Double {
        guard count > 1, confidenceSumOfSquares > 0 else { return 0 }
        let mean = averageConfidence
        let variance = Double(confidenceSumOfSquares) / Double(count) - mean * mean
        return variance > 0 ? variance.squareRoot() : 0
    }
}

public struct CreatorTagHistogram: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var classifierTypeID: String
    public var platformID: String
    public var creatorID: String
    public var stats: [String: CreatorTagStat]
    public var videoCount: Int
    public var updatedAtMilliseconds: Int64

    public init(
        classifierTypeID: String,
        platformID: String,
        creatorID: String,
        stats: [String: CreatorTagStat] = [:],
        videoCount: Int = 0,
        updatedAtMilliseconds: Int64 = WorkspaceCatalog.now()
    ) {
        self.id = Self.key(classifierTypeID: classifierTypeID, platformID: platformID, creatorID: creatorID)
        self.classifierTypeID = classifierTypeID
        self.platformID = platformID
        self.creatorID = creatorID
        self.stats = stats
        self.videoCount = videoCount
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    public static func key(classifierTypeID: String, platformID: String, creatorID: String) -> String {
        "\(classifierTypeID)\u{1F}\(platformID)\u{1F}\(creatorID)"
    }

    /// Fold one video's scored tags into the histogram (count-all).
    public mutating func record(_ tags: [ScoredTag], at milliseconds: Int64 = WorkspaceCatalog.now()) {
        for tag in tags {
            var stat = stats[tag.tagID] ?? CreatorTagStat()
            stat.count += 1
            stat.confidenceSum += tag.confidence
            stat.confidenceSumOfSquares += tag.confidence * tag.confidence
            stats[tag.tagID] = stat
        }
        videoCount += 1
        updatedAtMilliseconds = milliseconds
    }

    /// Tags with their averaged 1–5 confidence, strongest first — the prior fed
    /// to the model (with the "partial view-history sample" caveat).
    public func averagedTags(minimumAverage: Double = 0) -> [(tagID: String, averageConfidence: Double)] {
        stats
            .compactMap { key, stat -> (String, Double)? in
                let avg = stat.averageConfidence
                return avg >= minimumAverage ? (key, avg) : nil
            }
            .sorted { lhs, rhs in
                lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 > rhs.1
            }
            .map { (tagID: $0.0, averageConfidence: $0.1) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, classifierTypeID, platformID, creatorID, stats, videoCount, updatedAtMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        classifierTypeID = try container.decode(String.self, forKey: .classifierTypeID)
        platformID = try container.decode(String.self, forKey: .platformID)
        creatorID = try container.decode(String.self, forKey: .creatorID)
        stats = try container.decodeIfPresent([String: CreatorTagStat].self, forKey: .stats) ?? [:]
        videoCount = try container.decodeIfPresent(Int.self, forKey: .videoCount) ?? 0
        updatedAtMilliseconds = try container.decode(Int64.self, forKey: .updatedAtMilliseconds)
    }
}

public extension WorkspaceCatalog {
    /// Only automatic decisions consume this allowance.
    static let maximumRetainedVideoClassifications = 100_000
    static let minimumRetainedCreatorScore = 0.05
    static let creatorScoreTolerance = 0.05

    /// The current per-video classification for a type + platform + video.
    func videoClassification(classifierTypeID: String, platformID: String, entryID: String) -> VideoClassification? {
        classificationIndex.lookup(type: classifierTypeID, platform: platformID, id: entryID)
    }

    func classifications(platformID: String, entryID: String) -> [VideoClassification] {
        classificationIndex.matches(platform: platformID, id: entryID)
    }

    mutating func upsertVideoClassification(_ classification: VideoClassification) {
        classificationIndex.upsert(classification, limit: Self.maximumRetainedVideoClassifications)
    }

    /// Creator priors are derived only from the retained slots for that creator.
    func creatorHistogram(classifierTypeID: String, platformID: String, creatorID: String) -> CreatorTagHistogram? {
        classificationIndex.histogram(CreatorTagHistogram.key(classifierTypeID: classifierTypeID,
                                                               platformID: platformID, creatorID: creatorID))
    }

    mutating func rebuildAllCreatorHistograms() {
        classificationIndex = ClassificationIndex(videoClassifications)
    }

    /// Stores one authoritative correction per classifier type/platform/video.
    /// Replacing an existing identity retains its stable id, while new examples
    /// are kept newest-first. An automatic result cannot evict a correction or its note.
    mutating func appendCorrectionExample(_ example: CorrectionExample) {
        let identity = "\(example.classifierTypeID)\u{1F}\(example.platformID)\u{1F}\(example.entryID)"
        if let index = correctionExamples.firstIndex(where: {
            "\($0.classifierTypeID)\u{1F}\($0.platformID)\u{1F}\($0.entryID)" == identity
        }) {
            var replacement = example
            replacement.id = correctionExamples[index].id
            correctionExamples[index] = replacement
        } else {
            correctionExamples.insert(example, at: 0)
        }
        correctionExamples.sort {
            if $0.createdAtMilliseconds != $1.createdAtMilliseconds {
                return $0.createdAtMilliseconds > $1.createdAtMilliseconds
            }
            return $0.id < $1.id
        }
    }

    func validateClassificationStores() throws {
        guard classificationIndex.automaticCount <= Self.maximumRetainedVideoClassifications,
              !classificationIndex.invalidRecord else {
            throw WorkspaceCatalogError.invalidCollectedEntry("videoClassifications")
        }
        try llmUniqueIDs(correctionExamples.map(\.id))
    }
}

/// Uniqueness check local to the local-LLM stores (the catalog's own `unique`
/// helper is file-private to WorkspaceAssets.swift).
private func llmUniqueIDs(_ identifiers: [String]) throws {
    if Set(identifiers).count != identifiers.count {
        throw WorkspaceCatalogError.invalidCollectedEntry("duplicate-local-llm-id")
    }
}
