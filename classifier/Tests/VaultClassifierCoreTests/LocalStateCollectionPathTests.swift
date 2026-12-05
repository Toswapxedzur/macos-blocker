import Foundation
import XCTest
@testable import VaultClassifierCore

final class LocalStateCollectionPathTests: XCTestCase {
    private func fixture() throws -> (URL, LocalStateFile, LocalClassifierState) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("collection-paths-\(UUID().uuidString)")
        let file = LocalStateFile(url: root.appendingPathComponent("state.json"))
        var state = LocalClassifierState()
        state.workspaceCatalog.datasets[0].collectedEntries = [
            .init(id: "saved", platformID: "youtube", entryID: "youtube:video:saved",
                  creatorID: "youtube:channel:saved", creatorName: "Saved creator", entryType: "video",
                  title: "Saved title", firstObservedAtMilliseconds: 0, lastObservedAtMilliseconds: 0)
        ]
        try file.save(state)
        file.flushSynchronously()
        XCTAssertEqual(try file.load().workspaceCatalog.datasets[0].collectedEntries.count, 1)
        return (root, file, state)
    }

    private func images(_ root: URL) throws -> [String: Data] {
        let paths = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        var result: [String: Data] = [:]
        for case let url as URL in paths where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[String(url.path.dropFirst(root.path.count))] = try Data(contentsOf: url)
        }
        return result
    }

    func testSaveRefusesEmptyOrDotDatasetAndPlatformComponentsWithoutChangingFiles() throws {
        for value in ["", ".", ".."] {
            for dataset in [true, false] {
                let (root, file, original) = try fixture()
                defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
                let before = try images(root)
                var state = original
                if dataset { state.workspaceCatalog.datasets[0].id = value }
                else { state.workspaceCatalog.datasets[0].collectedEntries[0].platformID = value }
                XCTAssertThrowsError(try file.save(state), "\(dataset ? "dataset" : "platform"): \(value)")
                file.flushSynchronously()
                XCTAssertEqual(try images(root), before)
            }
        }
    }

    func testSaveRefusesDatasetPathAliasesBeforeReplacingStateOrCollectedFiles() throws {
        for ids in [["source/name", "source_name"], ["Data", "data"], ["caf\u{00e9}", "cafe\u{0301}"], ["same", "same"]] {
            let (root, file, original) = try fixture()
            defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
            let before = try images(root)
            var state = original
            let entry = original.workspaceCatalog.datasets[0].collectedEntries[0]
            state.workspaceCatalog.datasets = ids.enumerated().map { index, id in
                var own = entry
                own.id = "entry-\(index)"; own.entryID = "youtube:video:\(index)"
                return .init(id: id, name: id, collectedEntries: [own])
            }
            XCTAssertThrowsError(try file.save(state), ids.joined(separator: ", "))
            file.flushSynchronously()
            XCTAssertEqual(try images(root), before)
        }
    }

    func testSaveRefusesAliasedPlatformDirectoriesWithinOneDataset() throws {
        let (root, file, original) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let before = try images(root)
        var state = original
        var other = original.workspaceCatalog.datasets[0].collectedEntries[0]
        state.workspaceCatalog.datasets[0].collectedEntries[0].platformID = "source/name"
        other.id = "other"; other.entryID = "source:other"; other.platformID = "source_name"
        state.workspaceCatalog.datasets[0].collectedEntries.append(other)
        XCTAssertThrowsError(try file.save(state))
        file.flushSynchronously()
        XCTAssertEqual(try images(root), before)
    }

    func testLoadRefusesAmbiguousOrDotDatasetPathsAndPreservesSavedBytes() throws {
        for ids in [["."], ["source/name", "source_name"], ["Data", "data"]] {
            let (root, file, original) = try fixture()
            defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
            var state = original
            state.workspaceCatalog.datasets = ids.map { .init(id: $0, name: $0) }
            try JSONEncoder().encode(state).write(to: file.url)
            let before = try images(root)
            XCTAssertThrowsError(try LocalStateFile(url: file.url).load(), ids.joined(separator: ", "))
            XCTAssertEqual(try images(root), before)
        }
    }

    func testSaveDoesNotReplaceAnExistingStateWithAmbiguousCollectionPaths() throws {
        let (root, file, original) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        var malformed = original
        malformed.workspaceCatalog.datasets = ["source/name", "source_name"].map { .init(id: $0, name: $0) }
        try JSONEncoder().encode(malformed).write(to: file.url)
        let before = try images(root)
        XCTAssertThrowsError(try file.save(original))
        file.flushSynchronously()
        XCTAssertEqual(try images(root), before)
    }

    func testFinderMetadataNameCannotBeUsedAsAPlatformDirectory() throws {
        let (root, file, original) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let before = try images(root)
        var state = original
        state.workspaceCatalog.datasets[0].collectedEntries[0].platformID = ".DS_Store"
        XCTAssertThrowsError(try file.save(state))
        file.flushSynchronously()
        XCTAssertEqual(try images(root), before)
    }

    func testCaseAliasTransitionNeverDeletesTheReplacementDay() throws {
        for dataset in [true, false] {
            let (root, file, original) = try fixture()
            defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
            let before = try images(root)
            var state = original
            if dataset { state.workspaceCatalog.datasets[0].id = "LOCAL-DATASET" }
            else { state.workspaceCatalog.datasets[0].collectedEntries[0].platformID = "YouTube" }
            XCTAssertThrowsError(try file.save(state))
            file.flushSynchronously()
            XCTAssertEqual(try images(root), before)
        }
    }

    func testReplacementAndRetentionPreserveMalformedExistingDayPlatforms() throws {
        for aliases in [false, true] {
            for retention in [false, true] {
                let (root, file, original) = try fixture()
                defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
                var malformed = original.workspaceCatalog.datasets[0].collectedEntries
                malformed[0].platformID = aliases ? "source/name" : "."
                if aliases {
                    var other = malformed[0]
                    other.id = "other"; other.entryID = "source:other"; other.platformID = "source_name"
                    malformed.append(other)
                }
                let day = root.appendingPathComponent("collected/local-dataset/youtube/1970-01-01.json")
                try StorageSchemaPolicy(format: "classifier.collected").wrap(JSONEncoder().encode(malformed)).write(to: day)
                let before = try images(root)
                var state = original
                if retention { state.workspaceCatalog.datasets[0].collectedEntries = [] }
                else { state.workspaceCatalog.datasets[0].collectedEntries[0].observationCount += 1 }
                XCTAssertThrowsError(try file.save(state))
                file.flushSynchronously()
                XCTAssertEqual(try images(root), before)
            }
        }
    }

    func testLoadValidatesDayPlatformsBeforeInlineDeduplicationOrMigration() throws {
        for inline in [false, true] {
            let (root, file, original) = try fixture()
            defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
            var state = original
            if inline {
                state.schemaVersion = 8
                state.storageMetadata = StorageMetadata(format: "classifier.state", schemaVersion: 8)
            } else { state.workspaceCatalog.datasets[0].collectedEntries = [] }
            try JSONEncoder().encode(state).write(to: file.url)
            var malformed = original.workspaceCatalog.datasets[0].collectedEntries
            malformed[0].platformID = "."
            let day = root.appendingPathComponent("collected/local-dataset/youtube/1970-01-01.json")
            try StorageSchemaPolicy(format: "classifier.collected").wrap(JSONEncoder().encode(malformed)).write(to: day)
            let before = try images(root)
            XCTAssertThrowsError(try LocalStateFile(url: file.url).load())
            file.flushSynchronously()
            XCTAssertEqual(try images(root), before)
        }
    }

    func testUniqueExistingNormalizedDatasetPathStillRoundTrips() throws {
        let (root, file, initial) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        var state = initial
        state.workspaceCatalog.datasets[0].id = "Unique dataset/\u{96c6}\u{5408}"
        try file.save(state)
        file.flushSynchronously()
        let loaded = try LocalStateFile(url: file.url).load()
        XCTAssertEqual(loaded.workspaceCatalog.datasets[0].id, state.workspaceCatalog.datasets[0].id)
        XCTAssertEqual(loaded.workspaceCatalog.datasets[0].collectedEntries, state.workspaceCatalog.datasets[0].collectedEntries)
    }
}
