import XCTest
@testable import VaultClassifierCore

private actor EvidenceRecorder: ClassificationEngine {
    nonisolated let modelVersion = "fixture"
    private(set) var requests: [LLMClassificationRequest] = []
    private let beforeSend: @Sendable () throws -> Void
    init(beforeSend: @escaping @Sendable () throws -> Void = {}) {
        self.beforeSend = beforeSend
    }
    func classify(_ request: LLMClassificationRequest) async throws -> LLMClassificationResult {
        try beforeSend()
        try await Task { try ClassificationDispatchGuard.checkCancellation() }.value
        requests.append(request)
        return .init(tags: [.init(name: "Games", confidence: 5)])
    }
}

final class ClassificationEvidenceTests: XCTestCase {
    typealias Input = VideoClassificationPipeline.Input
    private let photo = Data("transient fixture image".utf8)

    private func fixture(_ settings: TaggingSettings, recorder: EvidenceRecorder) throws -> LocalClassifierCoordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { LocalStateFile.flushAllPendingWrites(); try? FileManager.default.removeItem(at: root) }
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: SeedPackageLoader.bundled(),
            stateFile: .init(url: root.appendingPathComponent("state.json")))
        var catalog = WorkspaceCatalog.starter()
        let tree = TagTreeAsset(id: "tree", name: "Topics", nodes: [.init(id: "games", name: "Games")])
        catalog.trees.append(tree)
        let dataset = catalog.datasets[0]
        catalog.classifierTypes.append(.init(id: "group", name: "Group", treeID: tree.id, treeRevision: tree.revision,
            datasetID: dataset.id, datasetRevision: dataset.revision, applicablePlatformIDs: ["youtube", "twitter"],
            tagging: settings, chatGPT: .init(accountID: "fixture", model: "fixture")))
        try coordinator.updateWorkspaceCatalog(catalog)
        coordinator.setFixtureEngine(recorder)
        return coordinator
    }

    func testImageConsentRequiresKnownExplicitKindAndIndependentOptIn() {
        for kind in ["video", "short", "live", "post", "other", "unknown", nil] {
            XCTAssertFalse(TaggingSettings().permitsImages(entryType: kind))
            XCTAssertEqual(TaggingSettings(videoThumbnails: true).permitsImages(entryType: kind),
                           ["video", "short", "live"].contains(kind))
            XCTAssertEqual(TaggingSettings(postImages: true).permitsImages(entryType: kind), kind == "post")
            XCTAssertEqual(TaggingSettings(otherImages: true).permitsImages(entryType: kind), kind == "other")
        }
    }

    func testMixedBatchOnlySendsPermittedPhotosAndSkipsDisabledKinds() async throws {
        let recorder = EvidenceRecorder()
        let coordinator = try fixture(.init(videoThumbnails: true, otherImages: true), recorder: recorder)
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].enabledYouTubeEntryTypes = ["short", "live", "post"]
        try coordinator.updateWorkspaceCatalog(catalog)
        let items = ["video", "post", "short", "live"].map { kind in
            Input(title: kind, entryID: kind == "post" ? "youtube:post:abc" : "youtube:video:" + kind,
                  creatorID: "creator", entryType: kind, imageJPEGs: [photo])
        }
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: items)
        _ = try await coordinator.classifyVideos(platformID: "twitter", items: [
            .init(title: "Preview", entryID: "twitter:status:1", creatorID: "creator", entryType: "other",
                  imageJPEGs: [photo, Data([2])]),
            .init(title: "Unknown", entryID: "twitter:status:2", creatorID: "creator", imageJPEGs: [photo])
        ])
        let requests = await recorder.requests
        XCTAssertEqual(requests.map(\.imageJPEGs), [[], [photo], [photo], [photo, Data([2])], []])
        let saved = try JSONEncoder().encode(coordinator.snapshot().workspaceCatalog)
        XCTAssertNil(saved.range(of: Data(photo.base64EncodedString().utf8)))
        XCTAssertNil(saved.range(of: photo))
        XCTAssertNil(coordinator.savedVideoTags(platformID: "youtube", entryID: "youtube:video:video"))
    }

    func testMoreImagesUpgradeCachedEvidenceAndNeverDisplaceHumanCorrection() async throws {
        let recorder = EvidenceRecorder()
        let coordinator = try fixture(.init(postImages: true), recorder: recorder)
        let id = "youtube:post:one"
        func observed(_ images: [Data], title: String = "Title") -> Input {
            Input(title: title, entryID: id, creatorID: "creator", entryType: "post", imageJPEGs: images)
        }
        func cached(_ input: Input) -> VideoTagsProjection? {
            coordinator.cachedVideoTags(platformID: "youtube", entryID: id, input: input)
        }
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [observed([])])
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.videoClassifications.first?.inputFingerprint,
                       "d8160d2b3b0e80c18cd1f37f2b33c9f9d0e77346e53a453d5ebcdfb1f2f8383c")
        XCTAssertNil(cached(observed([photo])))
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [observed([photo])])
        XCTAssertNotNil(cached(observed([])))
        XCTAssertNotNil(cached(observed([Data([3])])), "Different thumbnail resolution")
        let four = [photo, Data([2]), Data([3]), Data([4])]
        XCTAssertNil(cached(observed(four)), "More carousel images have loaded")
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [observed(four)])
        XCTAssertNotNil(cached(observed([photo])), "A partial view must not evict a fuller decision")
        XCTAssertNotNil(cached(observed(four.reversed())))
        XCTAssertNotNil(cached(observed([])))
        XCTAssertNil(cached(observed(four + [Data([5])])))
        XCTAssertNil(cached(observed([photo], title: "Changed")))
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.videoClassifications[0].source = .humanCorrected
        catalog.videoClassifications[0].tags = []
        try coordinator.updateWorkspaceCatalog(catalog)
        let changed = observed(four + [Data([5])], title: "Changed")
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [changed])
        XCTAssertEqual(cached(changed)?.tags, [])
        let count = await recorder.requests.count
        XCTAssertEqual(count, 3)
    }

    func testImageOnlyNeverDispatchesPlaceholderWithoutConsentAndImage() async throws {
        let recorder = EvidenceRecorder()
        let coordinator = try fixture(.init(postWordLimit: 1), recorder: recorder)
        func post(_ images: [Data]) -> Input {
            Input(title: "[Image-only post]", entryID: "youtube:post:1", creatorID: "creator",
                  entryType: "post", imageJPEGs: images, requiresImage: true)
        }
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [post([photo])])
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].tagging.postImages = true
        try coordinator.updateWorkspaceCatalog(catalog)
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [post([])])
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [post([photo])])
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertTrue(request.requiresImage)
        XCTAssertTrue(request.dynamicSuffix.contains("[Image-only post]"))
        XCTAssertEqual(request.imageJPEGs, [photo])
    }

    func testConsentRevokedWhileEngineWaitsCancelsChildSend() async throws {
        let coordinator = try fixture(.init(postImages: true), recorder: EvidenceRecorder())
        let recorder = EvidenceRecorder { [weak coordinator] in
            guard let coordinator else { throw CancellationError() }
            var catalog = coordinator.snapshot().workspaceCatalog
            catalog.classifierTypes[0].tagging.postImages = false
            try coordinator.updateWorkspaceCatalog(catalog)
        }
        coordinator.setFixtureEngine(recorder)
        do {
            _ = try await coordinator.classifyVideos(platformID: "youtube", items: [
                .init(title: "Caption", entryID: "youtube:post:one", creatorID: "creator",
                      entryType: "post", imageJPEGs: [photo])
            ])
            XCTFail("Revoked request dispatched")
        } catch is CancellationError {}
        let sent = await recorder.requests
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(coordinator.snapshot().workspaceCatalog.videoClassifications.isEmpty)
        try ClassificationDispatchGuard.checkCancellation()
    }

    func testOldPostClientsAndUnicodeBoundaries() {
        let legacy = Input(title: "One, two! Three", entryID: "youtube:post:1", creatorID: "creator")
        XCTAssertEqual(legacy.limitedPost(to: 2).title, "One, two!")
        let chinese = Input(title: "你好世界。", entryID: "twitter:status:2", creatorID: "c", entryType: "other")
        XCTAssertEqual(chinese.limitedPost(to: 1).title, "你好")
        let reddit = Input(title: "A separate headline", text: "one two three",
                           entryID: "reddit:post:3", creatorID: "c", entryType: "post").limitedPost(to: 2)
        XCTAssertEqual(reddit.title, "A separate headline")
        XCTAssertEqual(reddit.text, "one two")
        let long = String(repeating: "a", count: 499) + "🧑" + String(repeating: "b", count: 4000)
        let bounded = Input(title: "", text: long, entryID: "youtube:post:4", creatorID: "c").limitedPost(to: 100)
        XCTAssertEqual(bounded.title.utf16.count, 499)
        XCTAssertEqual(bounded.text?.utf16.count, 4000)
        XCTAssertFalse(bounded.title.contains("�"))
    }

    func testLongPostAppearsOnceWithGroupWordLimitAndMatchingCache() async throws {
        let recorder = EvidenceRecorder()
        let coordinator = try fixture(.init(postWordLimit: 102), recorder: recorder)
        let caption = "First " + String(repeating: "abcdefghij ", count: 100) + "Last! Excluded"
        let item = Input(title: String(caption.prefix(500)), text: caption, entryID: "youtube:post:1",
                         creatorID: "creator", entryType: "post")
        _ = try await coordinator.classifyVideos(platformID: "youtube", items: [item])
        let requests = await recorder.requests
        let prompt = try XCTUnwrap(requests.first?.dynamicSuffix)
        XCTAssertEqual(prompt.components(separatedBy: "First").count, 2)
        XCTAssertTrue(prompt.contains("Last!"))
        XCTAssertFalse(prompt.contains("Excluded"))
        XCTAssertNotNil(coordinator.cachedVideoTags(platformID: "youtube", entryID: item.entryID, input: item))
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].tagging.postWordLimit = 1
        try coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(coordinator.cachedVideoTags(platformID: "youtube", entryID: item.entryID, input: item))
    }
}
