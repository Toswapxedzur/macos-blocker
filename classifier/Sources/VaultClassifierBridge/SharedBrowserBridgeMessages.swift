import Foundation
import VaultClassifierCore

/// Bounded request/response shapes relayed over the shared local hub. These
/// messages contain no hub-authentication material; authentication is handled
/// before a peer is allowed to send any of them.
public struct NativeBridgeInfoRequest: Codable, Equatable, Sendable {
    public init() {}
}

/// `bridge-info` is a bare reachability ping: the hub-parity op the extension
/// and the mac hub allowlist, and the extension's cheap latency probe. It used
/// to carry the classifier's named policies; content-block policy now lives
/// entirely in the extension (the classifier is a pure tagging service), so
/// the body is intentionally empty.
public struct NativeBridgeInfoResponse: Codable, Equatable, Sendable {
    public init() {}
}

public struct NativeCollectionInfoRequest: Codable, Equatable, Sendable {
    public init() {}
}

/// Only the client inputs permitted for one active tagging group.
/// Never expose its account, model identifier, prompt or credentials.
public struct NativeEvidencePolicy: Codable, Equatable, Sendable {
    public let videoThumbnails: Bool
    public let postImages: Bool
    public let otherImages: Bool
    public let postWordLimit: Int
    public let enabledYouTubeEntryTypes: [String]

    public init(_ type: ClassifierTypeAsset, supportsImages: Bool) {
        videoThumbnails = supportsImages && type.tagging.videoThumbnails
        postImages = supportsImages && type.tagging.postImages
        otherImages = supportsImages && type.tagging.otherImages
        postWordLimit = type.tagging.postWordLimit
        enabledYouTubeEntryTypes = type.enabledYouTubeEntryTypes
    }

    public func permits(platform: String, kind: String?, entryID: String) -> Bool {
        guard entryID.hasPrefix(platform + ":") else { return false }
        switch (platform, kind) {
        case ("youtube", let kind?):
            guard enabledYouTubeEntryTypes.contains(kind) else { return false }
            return kind == "post" ? postImages && entryID.hasPrefix("youtube:post:")
                : videoThumbnails && entryID.hasPrefix("youtube:video:")
        case ("bilibili", "video"): return videoThumbnails && entryID.hasPrefix("bilibili:video:")
        case ("reddit", "post"): return postImages && entryID.hasPrefix("reddit:post:")
        case ("twitter", "post"): return postImages && entryID.hasPrefix("twitter:status:")
        case ("twitter", "mixed"): return postImages && otherImages && entryID.hasPrefix("twitter:status:")
        case ("twitter", "other"): return otherImages && entryID.hasPrefix("twitter:status:")
        default: return false
        }
    }
}

public struct NativeCollectionInfoResponse: Codable, Equatable, Sendable {
    public var enabledPlatformIDs: [String]
    public var classifierPlatformIDs: [String]
    public var taggingPlatformIDs: [String]
    public var evidencePolicies: [String: NativeEvidencePolicy]?
    /// True when the native app runs in the development environment. Lets the
    /// extension auto-enable dev logging without a manual toggle.
    public var developmentMode: Bool
    public init(enabledPlatformIDs: [String], classifierPlatformIDs: [String] = [], taggingPlatformIDs: [String] = [], developmentMode: Bool = false, evidencePolicies: [String: NativeEvidencePolicy]? = nil) {
        self.enabledPlatformIDs = enabledPlatformIDs.sorted()
        self.classifierPlatformIDs = classifierPlatformIDs.sorted()
        self.taggingPlatformIDs = taggingPlatformIDs.sorted()
        self.evidencePolicies = evidencePolicies
        self.developmentMode = developmentMode
    }

    private enum CodingKeys: String, CodingKey { case enabledPlatformIDs, classifierPlatformIDs, taggingPlatformIDs, developmentMode, evidencePolicies }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabledPlatformIDs = (try container.decodeIfPresent([String].self, forKey: .enabledPlatformIDs) ?? []).sorted()
        classifierPlatformIDs = (try container.decodeIfPresent([String].self, forKey: .classifierPlatformIDs) ?? []).sorted()
        taggingPlatformIDs = (try container.decodeIfPresent([String].self, forKey: .taggingPlatformIDs) ?? []).sorted()
        evidencePolicies = try container.decodeIfPresent([String: NativeEvidencePolicy].self, forKey: .evidencePolicies)
        developmentMode = try container.decodeIfPresent(Bool.self, forKey: .developmentMode) ?? false
    }
}

public struct NativeCollectionRequest: Codable, Equatable, Sendable {
    public var entry: EntryEvidence
    public var firstObservedAtMilliseconds: Int64?
    public var lastObservedAtMilliseconds: Int64?
    public var observationCount: Int?

    public init(
        entry: EntryEvidence,
        firstObservedAtMilliseconds: Int64? = nil,
        lastObservedAtMilliseconds: Int64? = nil,
        observationCount: Int? = nil
    ) {
        self.entry = entry
        self.firstObservedAtMilliseconds = firstObservedAtMilliseconds
        self.lastObservedAtMilliseconds = lastObservedAtMilliseconds
        self.observationCount = observationCount
    }
}

public struct NativeCollectionResponse: Codable, Equatable, Sendable {
    public var accepted: Bool
    public var inserted: Bool
    public init(accepted: Bool, inserted: Bool) { self.accepted = accepted; self.inserted = inserted }
}

// MARK: - Per-video tags

/// A request for one video's tags, keyed by the video's durable `entryID` and
/// carrying the evidence the on-device LLM classifies (the creator is only a
/// weak derived prior, not the key).
public struct NativeVideoTagsRequest: Codable, Equatable, Sendable {
    public var platformID: String
    public var entryID: String
    public var creatorID: String
    public var title: String
    public var entryType: String?
    public var newAppearance: Bool?
    public var summary: String?
    public var text: String?
    public var imageJPEGs: [Data]?
    public var imageOnly: Bool?

    public static let maximumTitleLength = 500
    public static let maximumEvidenceLength = 4_000

    public init(platformID: String, entryID: String, creatorID: String, title: String, summary: String? = nil, text: String? = nil, entryType: String? = nil, newAppearance: Bool? = nil,
                imageJPEGs: [Data]? = nil, imageOnly: Bool? = nil) {
        self.platformID = platformID
        self.entryID = entryID
        self.creatorID = creatorID
        self.title = title
        self.entryType = entryType
        self.newAppearance = newAppearance
        self.summary = summary
        self.text = text
        self.imageJPEGs = imageJPEGs
        self.imageOnly = imageOnly
    }

    private enum CodingKeys: String, CodingKey { case platformID, entryID, creatorID, title, summary, text, entryType, newAppearance, imageJPEGs, imageOnly }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platformID = try container.decode(String.self, forKey: .platformID)
        entryID = try container.decode(String.self, forKey: .entryID)
        creatorID = try container.decode(String.self, forKey: .creatorID)
        title = try container.decode(String.self, forKey: .title)
        entryType = try container.decodeIfPresent(String.self, forKey: .entryType)
        newAppearance = try container.decodeIfPresent(Bool.self, forKey: .newAppearance)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        imageJPEGs = try container.decodeIfPresent([Data].self, forKey: .imageJPEGs)
        imageOnly = try container.decodeIfPresent(Bool.self, forKey: .imageOnly)
    }


    public func validate() throws {
        guard NativeVideoTagsRequest.isValidPlatformID(platformID) else {
            throw NativeVideoTagsError.invalidPlatform
        }
        guard !entryID.isEmpty, entryID.count <= 256,
              entryID.hasPrefix("\(platformID):"),
              entryID == entryID.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw NativeVideoTagsError.invalidEvidence
        }
        guard !creatorID.isEmpty, creatorID.count <= 256,
              creatorID.hasPrefix("\(platformID):") else {
            throw NativeVideoTagsError.invalidEvidence
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= Self.maximumTitleLength else {
            throw NativeVideoTagsError.invalidEvidence
        }
        guard (summary?.count ?? 0) <= Self.maximumEvidenceLength,
              (text?.count ?? 0) <= Self.maximumEvidenceLength else {
            throw NativeVideoTagsError.invalidEvidence
        }
        if let images = imageJPEGs {
            guard !images.isEmpty, images.count <= 20, entryType != nil,
                  images.reduce(0, { $0 + $1.count }) <= 42_000,
                  images.allSatisfy({ $0.count >= 4 && $0.starts(with: [0xff, 0xd8, 0xff]) && $0.suffix(2) == Data([0xff, 0xd9]) })
            else { throw NativeVideoTagsError.invalidEvidence }
        }
        // With no pixels this requests a saved decision only.
        if imageOnly == true && entryType != "post" && entryType != "other" && entryType != "mixed" {
            throw NativeVideoTagsError.invalidEvidence
        }
        if let entryType {
            guard entryType.count <= 32, !entryType.isEmpty,
                  entryType.unicodeScalars.allSatisfy({ ($0.value >= 0x61 && $0.value <= 0x7a) || $0.value == 0x2d }) else {
                throw NativeVideoTagsError.invalidEvidence
            }
            if platformID == "youtube" {
                guard ["video", "short", "live", "post"].contains(entryType),
                      entryID.hasPrefix(entryType == "post" ? "youtube:post:" : "youtube:video:") else {
                    throw NativeVideoTagsError.invalidEvidence
                }
            }
        }
    }

    static func isValidPlatformID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64 && value.unicodeScalars.allSatisfy {
            ($0.value >= 0x61 && $0.value <= 0x7a) ||
            ($0.value >= 0x30 && $0.value <= 0x39) ||
            $0.value == 0x2d
        }
    }
}

public struct NativeVideoTagsResponse: Codable, Equatable, Sendable {
    public var platformID: String
    public var entryID: String
    public var tags: [NativeVideoTag]
    public var predicted: Bool
    /// True when the video is not yet classified: classification was queued and
    /// the caller should re-request shortly (the pill fills in on the next pass).
    public var pending: Bool
    /// No saved decision and this kind is switched off; the browser shows no pill.
    public var skipped: Bool
    /// A bounded, presentation-safe reason for a failed classification.
    public var failureCode: NativeVideoTagsFailureCode?

    public init(platformID: String, entryID: String, tags: [NativeVideoTag], predicted: Bool = false, pending: Bool = false, skipped: Bool = false, failureCode: NativeVideoTagsFailureCode? = nil) {
        self.platformID = platformID
        self.entryID = entryID
        self.tags = NativeVideoTag.accepted(tags)
        self.predicted = predicted
        self.pending = pending
        self.skipped = skipped
        self.failureCode = failureCode
    }

    private enum CodingKeys: String, CodingKey { case platformID, entryID, tags, predicted, pending, skipped, failureCode }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platformID = try container.decode(String.self, forKey: .platformID)
        entryID = try container.decode(String.self, forKey: .entryID)
        tags = NativeVideoTag.accepted(try container.decode([NativeVideoTag].self, forKey: .tags))
        predicted = try container.decodeIfPresent(Bool.self, forKey: .predicted) ?? false
        pending = try container.decodeIfPresent(Bool.self, forKey: .pending) ?? false
        skipped = try container.decodeIfPresent(Bool.self, forKey: .skipped) ?? false
        failureCode = try container.decodeIfPresent(NativeVideoTagsFailureCode.self, forKey: .failureCode)
    }
}

public enum NativeVideoTagsFailureCode: String, Codable, Equatable, Sendable {
    case limitReached, rateLimited, signInRequired, accessDenied, modelUnavailable
    case serviceUnavailable, connectionIssue, invalidResponse, requestRejected, taggingFailed
}

/// Unsolicited push emitted when queued classification completes: the hub
/// relays it to every connected browser so provisional pills resolve without
/// polling. Reuses the batch response item shape (including its color-pair
/// filtering) so pushed tags are exactly what a re-request would return.
public struct NativeVideoTagsBroadcast: Codable, Equatable, Sendable {
    public var platformID: String
    public var items: [NativeVideoTagsBatchResponseItem]

    public init(platformID: String, items: [NativeVideoTagsBatchResponseItem]) {
        self.platformID = platformID
        self.items = items
    }
}

/// One video inside a batched per-video request. `platformID` rides on the
/// envelope; per item the entryID + evidence travel.
public struct NativeVideoTagsBatchItem: Codable, Equatable, Sendable {
    public var entryID: String
    public var creatorID: String
    public var title: String
    public var entryType: String?
    public var newAppearance: Bool?
    public var summary: String?
    public var text: String?
    public var imageJPEGs: [Data]?
    public var imageOnly: Bool?

    public init(entryID: String, creatorID: String, title: String, summary: String? = nil, text: String? = nil, entryType: String? = nil, newAppearance: Bool? = nil,
                imageJPEGs: [Data]? = nil, imageOnly: Bool? = nil) {
        self.entryID = entryID
        self.creatorID = creatorID
        self.title = title
        self.entryType = entryType
        self.newAppearance = newAppearance
        self.summary = summary
        self.text = text
        self.imageJPEGs = imageJPEGs
        self.imageOnly = imageOnly
    }

    private enum CodingKeys: String, CodingKey { case entryID, creatorID, title, summary, text, entryType, newAppearance, imageJPEGs, imageOnly }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entryID = try container.decode(String.self, forKey: .entryID)
        creatorID = try container.decode(String.self, forKey: .creatorID)
        title = try container.decode(String.self, forKey: .title)
        entryType = try container.decodeIfPresent(String.self, forKey: .entryType)
        newAppearance = try container.decodeIfPresent(Bool.self, forKey: .newAppearance)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        imageJPEGs = try container.decodeIfPresent([Data].self, forKey: .imageJPEGs)
        imageOnly = try container.decodeIfPresent(Bool.self, forKey: .imageOnly)
    }

}

public struct NativeVideoTagsBatchRequest: Codable, Equatable, Sendable {
    public var platformID: String
    public var items: [NativeVideoTagsBatchItem]

    public static let maximumItems = 64

    public init(platformID: String, items: [NativeVideoTagsBatchItem]) {
        self.platformID = platformID
        self.items = items
    }

    public func validate() throws {
        guard NativeVideoTagsRequest.isValidPlatformID(platformID) else {
            throw NativeVideoTagsError.invalidPlatform
        }
        guard items.count <= Self.maximumItems else { throw NativeVideoTagsError.invalidEvidence }
        for item in items {
            try NativeVideoTagsRequest(
                platformID: platformID, entryID: item.entryID, creatorID: item.creatorID,
                title: item.title, summary: item.summary, text: item.text, entryType: item.entryType,
                imageJPEGs: item.imageJPEGs, imageOnly: item.imageOnly
            ).validate()
        }
    }
}

public struct NativeVideoTagsBatchResponseItem: Codable, Equatable, Sendable {
    public var entryID: String
    public var tags: [NativeVideoTag]
    public var predicted: Bool
    public var pending: Bool
    public var skipped: Bool
    public var failureCode: NativeVideoTagsFailureCode?

    public init(entryID: String, tags: [NativeVideoTag], predicted: Bool = false, pending: Bool = false, skipped: Bool = false, failureCode: NativeVideoTagsFailureCode? = nil) {
        self.entryID = entryID
        self.tags = NativeVideoTag.accepted(tags)
        self.predicted = predicted
        self.pending = pending
        self.skipped = skipped
        self.failureCode = failureCode
    }

    private enum CodingKeys: String, CodingKey { case entryID, tags, predicted, pending, skipped, failureCode }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entryID = try container.decode(String.self, forKey: .entryID)
        tags = NativeVideoTag.accepted(try container.decode([NativeVideoTag].self, forKey: .tags))
        predicted = try container.decodeIfPresent(Bool.self, forKey: .predicted) ?? false
        pending = try container.decodeIfPresent(Bool.self, forKey: .pending) ?? false
        skipped = try container.decodeIfPresent(Bool.self, forKey: .skipped) ?? false
        failureCode = try container.decodeIfPresent(NativeVideoTagsFailureCode.self, forKey: .failureCode)
    }
}

public struct NativeVideoTagsBatchResponse: Codable, Equatable, Sendable {
    public var platformID: String
    public var items: [NativeVideoTagsBatchResponseItem]

    public init(platformID: String, items: [NativeVideoTagsBatchResponseItem]) {
        self.platformID = platformID
        self.items = items
    }
}

/// Dev-only: a structured log line forwarded from an extension layer into the
/// unified VaultDevLog. The native side only persists it in the development
/// environment; it is discarded otherwise.
public struct NativeDevLogRequest: Codable, Equatable, Sendable {
    public var layer: String
    public var event: String
    public var fields: [String: String]

    public static let maximumFields = 24
    public static let maximumValueLength = 512

    public init(layer: String, event: String, fields: [String: String] = [:]) {
        self.layer = layer
        self.event = event
        self.fields = fields
    }

    private enum CodingKeys: String, CodingKey { case layer, event, fields }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layer = try container.decode(String.self, forKey: .layer)
        event = try container.decode(String.self, forKey: .event)
        fields = try container.decodeIfPresent([String: String].self, forKey: .fields) ?? [:]
    }

    public func validate() throws {
        guard !layer.isEmpty, layer.count <= 32,
              !event.isEmpty, event.count <= 200,
              fields.count <= Self.maximumFields,
              fields.allSatisfy({ $0.key.count <= 64 && $0.value.count <= Self.maximumValueLength }) else {
            throw NativeBridgePayloadError.invalidPayload
        }
    }
}

public struct NativeDevLogResponse: Codable, Equatable, Sendable {
    public var accepted: Bool
    public init(accepted: Bool) { self.accepted = accepted }
}

public struct NativeVideoTag: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var lightColorHex: String
    public var darkColorHex: String
    /// Model confidence 1...5 (0 = unknown, e.g. a hand-built tag). Carried so
    /// custom content-block rules can gate on confidence in the extension.
    public var confidence: Int

    public init(id: String, name: String, lightColorHex: String, darkColorHex: String, confidence: Int = 0) {
        self.id = id
        self.name = name
        self.lightColorHex = TagColorAssignment.normalizedHex(lightColorHex) ?? ""
        self.darkColorHex = TagColorAssignment.normalizedHex(darkColorHex) ?? ""
        self.confidence = max(0, min(5, confidence))
    }

    private enum CodingKeys: String, CodingKey { case id, name, lightColorHex, darkColorHex, confidence }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            lightColorHex: try c.decode(String.self, forKey: .lightColorHex),
            darkColorHex: try c.decode(String.self, forKey: .darkColorHex),
            confidence: try c.decodeIfPresent(Int.self, forKey: .confidence) ?? 0
        )
    }

    /// Catalog validation has no per-content tag-count limit.
    public static func catalogAccepted(_ tags: [NativeVideoTag]) -> [NativeVideoTag] {
        tags.filter { TagColorAssignment.isValidThemePair(lightHex: $0.lightColorHex, darkHex: $0.darkColorHex) }
    }

    public static func accepted(_ tags: [NativeVideoTag]) -> [NativeVideoTag] {
        Array(catalogAccepted(tags).prefix(16))
    }

}

// MARK: - In-page tag correction (classifier-taxonomy + submit-correction)

/// The predictable tag choices the in-page pill UI offers for one platform.
public struct NativeClassifierTaxonomyRequest: Codable, Equatable, Sendable {
    public var platformID: String
    public var offset: Int
    public var limit: Int
    public var query: String
    public init(platformID: String, offset: Int = 0, limit: Int = 128, query: String = "") {
        self.platformID = platformID; self.offset = offset; self.limit = limit; self.query = query
    }
    private enum CodingKeys: String, CodingKey { case platformID, offset, limit, query }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(platformID: try c.decode(String.self, forKey: .platformID),
                  offset: try c.decodeIfPresent(Int.self, forKey: .offset) ?? 0,
                  limit: try c.decodeIfPresent(Int.self, forKey: .limit) ?? 128,
                  query: try c.decodeIfPresent(String.self, forKey: .query) ?? "")
    }
    public func validate() throws {
        guard NativeVideoTagsRequest.isValidPlatformID(platformID) else { throw NativeVideoTagsError.invalidPlatform }
        guard offset >= 0, (1...256).contains(limit), query.count <= 200 else { throw NativeBridgePayloadError.invalidPayload }
    }
}

public struct NativeClassifierTypeTaxonomy: Codable, Equatable, Sendable {
    public var typeID: String
    public var name: String
    public var tags: [NativeVideoTag]
    public init(typeID: String, name: String, tags: [NativeVideoTag]) {
        self.typeID = typeID
        self.name = name
        self.tags = tags
    }
}

public struct NativeClassifierTaxonomyResponse: Codable, Equatable, Sendable {
    public var platformID: String
    public var types: [NativeClassifierTypeTaxonomy]
    public var nextOffset: Int?
    public var total: Int
    public init(platformID: String, types: [NativeClassifierTypeTaxonomy], nextOffset: Int? = nil, total: Int? = nil) {
        self.platformID = platformID; self.types = types; self.nextOffset = nextOffset
        self.total = total ?? types.reduce(0) { $0 + $1.tags.count }
    }
    public static func page(_ types: [NativeClassifierTypeTaxonomy], request: NativeClassifierTaxonomyRequest) -> Self {
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var position = 0, page: [NativeClassifierTypeTaxonomy] = []
        for type in types {
            var tags: [NativeVideoTag] = []
            for tag in type.tags where query.isEmpty || tag.name.localizedCaseInsensitiveContains(query) {
                if position >= request.offset && position - request.offset < request.limit { tags.append(tag) }
                position += 1
            }
            if !tags.isEmpty { page.append(.init(typeID: type.typeID, name: type.name, tags: tags)) }
        }
        let next = request.offset < position && position - request.offset > request.limit ? request.offset + request.limit : nil
        return Self(platformID: request.platformID, types: page, nextOffset: next, total: position)
    }
}

/// A user correction from the in-page pill UI: the authoritative tag set for one
/// video under one classifier type.
public struct NativeSubmitCorrectionRequest: Codable, Equatable, Sendable {
    public var platformID: String
    public var entryID: String
    public var creatorID: String
    public var typeID: String
    public var correctTagIDs: [String]

    public init(platformID: String, entryID: String, creatorID: String, typeID: String, correctTagIDs: [String]) {
        self.platformID = platformID
        self.entryID = entryID
        self.creatorID = creatorID
        self.typeID = typeID
        self.correctTagIDs = correctTagIDs
    }

    public func validate() throws {
        guard NativeVideoTagsRequest.isValidPlatformID(platformID) else {
            throw NativeVideoTagsError.invalidPlatform
        }
        guard !entryID.isEmpty, entryID.count <= 256, entryID.hasPrefix("\(platformID):"),
              !creatorID.isEmpty, creatorID.count <= 256, creatorID.hasPrefix("\(platformID):"),
              !typeID.isEmpty, typeID.count <= 256,
              correctTagIDs.count <= CorrectionExample.maximumTagIDs,
              correctTagIDs.allSatisfy({ !$0.isEmpty && $0.count <= 256 }) else {
            throw NativeVideoTagsError.invalidEvidence
        }
    }
}

public struct NativeSubmitCorrectionResponse: Codable, Equatable, Sendable {
    public var platformID: String
    public var entryID: String
    public var tags: [NativeVideoTag]
    public init(platformID: String, entryID: String, tags: [NativeVideoTag]) {
        self.platformID = platformID
        self.entryID = entryID
        self.tags = tags
    }
}

public enum NativeCollectionDiagnosticEvent: String, CaseIterable, Codable, Sendable {
    case collectorStarted = "collector-started"
    case collectionInfoRequested = "collection-info-requested"
    case collectionInfoEnabled = "collection-info-enabled"
    case collectionInfoDisabled = "collection-info-disabled"
    case collectionInfoFailed = "collection-info-failed"
    case pageEvidenceReady = "page-evidence-ready"
    case pageEvidenceMissing = "page-evidence-missing"
    case collectionRequested = "collection-requested"
    case collectionAccepted = "collection-accepted"
    case collectionRejected = "collection-rejected"
}

public enum NativeCollectionDiagnosticDetail: String, CaseIterable, Codable, Sendable {
    case missingVideoID = "missing-video-id"
    case missingWatchRoot = "missing-watch-root"
    case missingContentID = "missing-content-id"
    case missingContentRoot = "missing-content-root"
    case missingTitle = "missing-title"
    case missingCreator = "missing-creator"
    case missingSource = "missing-source"
    case runtimeLastError = "runtime-last-error"
    case bridgeUnavailable = "bridge-unavailable"
    case rejected
    case timeout
}

public struct NativeCollectionDiagnosticRequest: Codable, Equatable, Sendable {
    public var platformID: String
    public var event: NativeCollectionDiagnosticEvent
    public var detail: NativeCollectionDiagnosticDetail?

    public init(platformID: String, event: NativeCollectionDiagnosticEvent, detail: NativeCollectionDiagnosticDetail? = nil) {
        self.platformID = platformID
        self.event = event
        self.detail = detail
    }

    public func validate() throws {
        guard !platformID.isEmpty, platformID.count <= 64,
              platformID.unicodeScalars.allSatisfy({
                  ($0.value >= 0x61 && $0.value <= 0x7a) ||
                  ($0.value >= 0x30 && $0.value <= 0x39) ||
                  $0.value == 0x2d
              }) else {
            throw NativeCollectionDiagnosticError.invalidPlatform
        }
    }
}

public struct NativeCollectionDiagnosticResponse: Codable, Equatable, Sendable {
    public var accepted: Bool
    public init(accepted: Bool) { self.accepted = accepted }
}

public enum NativeCollectionDiagnosticError: Error, LocalizedError, Sendable {
    case invalidPlatform

    public var errorDescription: String? {
        switch self {
        case .invalidPlatform: return "The collection diagnostic platform is invalid."
        }
    }
}

public enum NativeVideoTagsError: Error, LocalizedError, Sendable {
    case invalidPlatform
    case invalidEvidence

    public var errorDescription: String? {
        switch self {
        case .invalidPlatform: return "The video-tag platform is invalid."
        case .invalidEvidence: return "The video-tag evidence is invalid."
        }
    }
}

public enum NativeBridgePayloadError: Error, LocalizedError, Sendable {
    case invalidPayload

    public var errorDescription: String? { "The bridge payload is invalid." }
}
