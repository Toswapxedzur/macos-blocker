import Foundation
import XCTest
@testable import VaultClassifierCore

final class IndexedTagTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var file: LocalStateFile { LocalStateFile(url: root.appendingPathComponent("state.json")) }
    var pages: URL { ClassificationPages.directory(file.url) }

    override func tearDownWithError() throws {
        _ = file.flushSynchronously()
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func row(_ id: Int, corrected: Bool = false) -> VideoClassification {
        .init(id: "id\(id)", classifierTypeID: "group", platformID: "youtube", entryID: "post\(id)",
              creatorID: "creator\(id % 1000)", treeID: "tree", treeRevision: 1,
              tags: corrected ? [] : [.init(tagID: "games", confidence: 5)],
              inputFingerprint: String(repeating: "x", count: 64), source: corrected ? .humanCorrected : .model,
              modelVersion: "cloud", createdAtMilliseconds: Int64(id), updatedAtMilliseconds: Int64(id))
    }

    func saved(_ state: LocalClassifierState, _ id: Int) -> VideoClassification? {
        state.workspaceCatalog.videoClassification(classifierTypeID: "group", platformID: "youtube", entryID: "post\(id)")
    }

    func names() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: pages.path))
    }

    func publish(_ state: LocalClassifierState) throws {
        try file.save(state)
        XCTAssertNil(file.flushSynchronously())
    }

    func testFullCapacityLookupEvictionAndRestart() throws {
        XCTAssertEqual(WorkspaceCatalog.maximumRetainedVideoClassifications, 100_000)
        var state = LocalClassifierState()
        let tree = TagTreeAsset(id: "tree", name: "Topics", nodes: [.init(id: "games", name: "Games")])
        state.workspaceCatalog.trees.append(tree)
        let data = state.workspaceCatalog.datasets[0]
        let group = ClassifierTypeAsset(id: "group", name: "YouTube", treeID: tree.id, treeRevision: tree.revision,
                                        datasetID: data.id, datasetRevision: data.revision, applicablePlatformIDs: ["youtube"],
                                        chatGPT: .init(accountID: "fixture", model: "fixture"))
        state.workspaceCatalog.classifierTypes = [group]
        state.workspaceCatalog.videoClassifications = [row(-1, corrected: true)] + (0..<100_000).map { row($0) }
        var current = row(99_999)
        current.modelVersion = group.cloudModelVersion + "+p7"
        current.inputFingerprint = CloudClassificationCurrency.input(title: "Games", summary: nil, text: nil,
                                                                      creatorID: current.creatorID, creatorName: nil)
        state.workspaceCatalog.upsertVideoClassification(current)
        try state.workspaceCatalog.validateClassificationStores()
        let start = Date()
        try publish(state)
        let published = Date()
        let first = try names()
        XCTAssertEqual(first.count, 196)
        let baseline = state
        let lookup = Date()
        var found = 0
        for i in 0..<100_000 where saved(state, i) != nil { found += 1 }
        let done = Date()
        XCTAssertEqual(found, 100_000)
        state.workspaceCatalog.upsertVideoClassification(row(100_000))
        let writing = Date()
        try publish(state)
        let written = Date()
        XCTAssertEqual(first.subtracting(try names()).count, 1)
        XCTAssertEqual(try names().subtracting(first).count, 1)
        XCTAssertNotNil(saved(baseline, 0))
        XCTAssertNil(saved(state, 0))
        XCTAssertEqual(saved(state, -1), row(-1, corrected: true))
        XCTAssertEqual(saved(state, 100_000), row(100_000))
        let reload = Date()
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: SeedPackageLoader.bundled(), stateFile: file)
        let reopened = coordinator.snapshot()
        let end = Date()
        var hits = 0
        for _ in 0..<1_000 {
            let result = coordinator.cachedVideoTags(platformID: "youtube", entryID: current.entryID,
                input: .init(title: "Games", entryID: current.entryID, creatorID: current.creatorID))
            if result?.tags.first?.id == "games" { hits += 1 }
        }
        XCTAssertEqual(hits, 1_000)
        print("INDEX_BENCH coordinator1000=\(Date().timeIntervalSince(end))")
        XCTAssertEqual(coordinator.cachedVideoTags(platformID: "youtube", entryID: "post-1")?.tags.count, 0)
        XCTAssertNil(coordinator.cachedVideoTags(platformID: "youtube", entryID: "post0"))
        print("INDEX_BENCH seconds initial=\(published.timeIntervalSince(start)) lookup100k=\(done.timeIntervalSince(lookup)) update=\(writing.timeIntervalSince(done)) saveDelta=\(written.timeIntervalSince(writing)) reopen=\(end.timeIntervalSince(reload))")
        XCTAssertEqual(reopened.workspaceCatalog.classificationIndex.count, 100_001)
        XCTAssertEqual(reopened.workspaceCatalog.classificationIndex.automaticCount, 100_000)
        XCTAssertEqual(saved(reopened, -1), row(-1, corrected: true))
        XCTAssertNil(saved(reopened, 0))
        XCTAssertEqual(saved(reopened, 100_000), row(100_000))
        XCTAssertEqual(reopened.workspaceCatalog.classificationIndex, state.workspaceCatalog.classificationIndex)
    }

    func testManualDecisionsAndNotesBeyondFormerBoundAndPortableBackup() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = (0..<5_001).map { row($0, corrected: true) }
        func example(_ i: Int) -> CorrectionExample {
            .init(id: "note\(i)", classifierTypeID: "group", platformID: "youtube", entryID: "post\(i)",
                  creatorID: "c", title: "Item", correctTagIDs: [], note: "keep", createdAtMilliseconds: Int64(i))
        }
        state.workspaceCatalog.correctionExamples = (0..<5_000).map(example)
        state.workspaceCatalog.appendCorrectionExample(example(5000))
        state.workspaceCatalog.upsertVideoClassification(row(0))
        XCTAssertEqual(saved(state, 0), row(0, corrected: true))
        var replacement = row(1, corrected: true)
        replacement.tags = [.init(tagID: "new", confidence: 5)]
        state.workspaceCatalog.upsertVideoClassification(replacement)
        try publish(state)
        let loaded = try file.load()
        let data = try JSONEncoder().encode(ClassifierBackupPayload(state: loaded))
        let copy = try JSONDecoder().decode(ClassifierBackupPayload.self, from: data)
        XCTAssertEqual(copy.workspaceCatalog, state.workspaceCatalog)
        XCTAssertEqual(copy.workspaceCatalog.correctionExamples.last, example(0))
        XCTAssertEqual(copy.workspaceCatalog.correctionExamples.count, 5_001)
        XCTAssertEqual(saved(loaded, 1), replacement)
    }

    func testInterruptedLegacyMigrationAndDamagedPageRefuseOverwrite() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = (0..<5_000).map { row($0, corrected: $0 == 0) }
        var legacy = state
        legacy.schemaVersion = 9
        legacy.storageMetadata = StorageSchemaPolicy(format: "classifier.state", currentSchema: 9).metadata
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(legacy)
        try bytes.write(to: file.url)
        // Simulate a stop after writing immutable pages but before replacing the state file.
        _ = try ClassificationPages.stage(state.workspaceCatalog.classificationIndex, at: file.url, previous: .init(), staging: .init())
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        let migrated = try file.load()
        XCTAssertNil(file.flushSynchronously())
        XCTAssertEqual(migrated.workspaceCatalog, state.workspaceCatalog)
        XCTAssertEqual(try file.load().workspaceCatalog, state.workspaceCatalog)
        let current = try Data(contentsOf: file.url)
        XCTAssertLessThan(current.count, bytes.count / 2)
        let page = pages.appendingPathComponent(try XCTUnwrap(names().first))
        let original = try Data(contentsOf: page)
        let bad = Data("unexpected".utf8)
        try bad.write(to: page, options: .atomic)
        XCTAssertThrowsError(try file.load())
        try file.save(state)
        let status = try XCTUnwrap(file.flushSynchronously())
        XCTAssertEqual(status.phase, .unsaved)
        XCTAssertEqual(try Data(contentsOf: file.url), current)
        XCTAssertEqual(try Data(contentsOf: page), bad)
        try original.write(to: page, options: .atomic)
        XCTAssertTrue(file.retryPendingPublication(generation: status.generation))
        XCTAssertNil(file.flushSynchronously())
        XCTAssertEqual(try file.load().workspaceCatalog, state.workspaceCatalog)
    }

    func testEvictionUpdatesCreatorMembershipAndManualConversionFreesSlot() {
        var index = ClassificationIndex()
        for i in [4, 2, 3] { index.upsert(row(i), limit: 3) }
        index.upsert(row(5), limit: 3)
        XCTAssertNil(index.histogram("group\u{1f}youtube\u{1f}creator2"))
        index.upsert(row(3, corrected: true), limit: 3)
        index.upsert(row(6), limit: 3)
        index.upsert(row(7), limit: 3)
        XCTAssertEqual(index.count, 4)
        XCTAssertEqual(index.automaticCount, 3)
        XCTAssertEqual(index.matches(platform: "youtube", id: "post3"), [row(3, corrected: true)])
        XCTAssertTrue(index.matches(platform: "youtube", id: "post4").isEmpty)
        var other = row(3)
        other.classifierTypeID = "other"
        other.id = "other"
        other.updatedAtMilliseconds = 8
        index.upsert(other, limit: 3)
        XCTAssertEqual(index.matches(platform: "youtube", id: "post3").count, 2)
        XCTAssertEqual(index.lookup(type: "group", platform: "youtube", id: "post3")?.source, .humanCorrected)
    }

    func testRefuseDamagedLegacyAndUnsupportedIndexWithoutChangingSource() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = [row(0, corrected: true)]
        state.schemaVersion = 9
        state.storageMetadata = StorageSchemaPolicy(format: "classifier.state", currentSchema: 9).metadata
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for key in ["workspaceCatalog", "videoClassifications", "correctionExamples", "source", "tags", "future", "path"] {
            var mutated = document
            var catalog = try XCTUnwrap(mutated["workspaceCatalog"] as? [String: Any])
            var rows = try XCTUnwrap(catalog["videoClassifications"] as? [[String: Any]])
            switch key {
            case "source", "tags":
                rows[0].removeValue(forKey: key)
                catalog["videoClassifications"] = rows
            case "future", "path":
                catalog["videoClassifications"] = ["version": key == "future" ? 2 : 1, "count": 1,
                    "digests": [key == "future" ? String(repeating: "a", count: 64) : "../outside"]]
            default: catalog.removeValue(forKey: key)
            }
            mutated["workspaceCatalog"] = key == "workspaceCatalog" ? nil : catalog
            let bytes = try JSONSerialization.data(withJSONObject: mutated)
            try bytes.write(to: file.url)
            XCTAssertThrowsError(try file.load(), key)
            XCTAssertThrowsError(try file.save(LocalClassifierState()), key)
            XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        }
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(row(5))) as? [String: Any])
        legacy["source"] = "modelKnowledge"
        XCTAssertEqual(try JSONDecoder().decode(VideoClassification.self,
            from: JSONSerialization.data(withJSONObject: legacy)).source, .model)
        legacy["source"] = "future"
        XCTAssertThrowsError(try JSONDecoder().decode(VideoClassification.self,
            from: JSONSerialization.data(withJSONObject: legacy)))
    }

    func testInvalidBulkEditAndOrphanedNotesDoNotReplaceValidData() throws {
        var state = LocalClassifierState()
        let note = CorrectionExample(classifierTypeID: "group", platformID: "youtube", entryID: "post8",
                                     creatorID: "creator8", title: "Saved note", correctTagIDs: [])
        state.workspaceCatalog.appendCorrectionExample(note)
        state.workspaceCatalog.videoClassifications = [row(1, corrected: true)]
        state.schemaVersion = 9
        state.storageMetadata = StorageSchemaPolicy(format: "classifier.state", currentSchema: 9).metadata
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file.url)
        var loaded = try file.load()
        XCTAssertNil(file.flushSynchronously())
        XCTAssertNil(saved(loaded, 8))
        XCTAssertEqual(loaded.workspaceCatalog.correctionExamples, [note])
        let bytes = try Data(contentsOf: file.url)
        loaded.workspaceCatalog.videoClassifications = [row(1), row(1, corrected: true)]
        XCTAssertThrowsError(try file.save(loaded))
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        XCTAssertEqual(saved(try file.load(), 1)?.source, .humanCorrected)
    }

    #if os(macOS)
    func testFailedMainWriteAndDiscardLeaveOnlyOriginalPages() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = (0..<800).map { row($0) }
        try publish(state)
        let original = try names()
        let bytes = try Data(contentsOf: file.url)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.url.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.url.path) }
        state.workspaceCatalog.upsertVideoClassification(row(8, corrected: true))
        try file.save(state)
        let failure = try XCTUnwrap(file.flushSynchronously())
        XCTAssertEqual(failure.phase, .unsaved)
        let restored = try XCTUnwrap(file.discardPendingPublication(generation: failure.generation) { $0 })
        XCTAssertEqual(saved(restored, 8)?.source, .model)
        XCTAssertEqual(try names(), original)
        XCTAssertEqual(try Data(contentsOf: file.url), bytes)
    }
    #endif

    func testStageRechecksNewBytesAndRejectsOrphanedPages() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = (0..<800).map { row($0) }
        let staging = ClassificationPages.Staging()
        let receipt = try ClassificationPages.stage(state.workspaceCatalog.classificationIndex, at: file.url,
                                                     previous: .init(), staging: staging)
        let page = pages.appendingPathComponent(try XCTUnwrap(names().first))
        try Data("external replacement".utf8).write(to: page, options: .atomic)
        XCTAssertThrowsError(try ClassificationPages.verifyStaged(receipt, previous: .init(), at: file.url))
        staging.cancel()
        XCTAssertEqual(try names(), [page.lastPathComponent])
        XCTAssertThrowsError(try file.load())
    }

    func testInPlaceChangeWithRestoredTimestampCannotPassSettingsSave() throws {
        var state = LocalClassifierState()
        state.workspaceCatalog.videoClassifications = (0..<600).map { row($0) }
        try publish(state)
        let original = try Data(contentsOf: file.url)
        let page = pages.appendingPathComponent(try XCTUnwrap(names().first))
        let timestamp = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: page.path)[.modificationDate] as? Date)
        let bytes = try Data(contentsOf: page)
        let handle = try FileHandle(forWritingTo: page)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: page.path)
        XCTAssertEqual(try Data(contentsOf: page).count, bytes.count)
        state.settings.classificationEnabled.toggle()
        try file.save(state)
        let failure = try XCTUnwrap(file.flushSynchronously())
        XCTAssertEqual(failure.phase, .unsaved)
        XCTAssertEqual(try Data(contentsOf: file.url), original)
        try bytes.write(to: page, options: .atomic)
        XCTAssertTrue(file.retryPendingPublication(generation: failure.generation))
        XCTAssertNil(file.flushSynchronously())
        XCTAssertEqual(try file.load().settings, state.settings)
    }
}
