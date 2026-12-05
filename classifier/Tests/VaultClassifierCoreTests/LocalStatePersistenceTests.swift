import Foundation
import XCTest
@testable import VaultClassifierCore

final class LocalStatePersistenceTests: XCTestCase {
    private func fixture() throws -> (URL, LocalStateFile, LocalClassifierState, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("local-state-preservation-\(UUID().uuidString)")
        let file = LocalStateFile(url: root.appendingPathComponent("state.json"))
        var state = LocalClassifierState()
        state.workspaceCatalog.datasets[0].collectedEntries = [
            .init(id: "saved", platformID: "youtube", entryID: "youtube:video:saved",
                  creatorID: "youtube:channel:saved", creatorName: "Saved creator", entryType: "video",
                  title: "Saved title 保持", firstObservedAtMilliseconds: 0, lastObservedAtMilliseconds: 0)
        ]
        try file.save(state)
        file.flushSynchronously()
        let day = root.appendingPathComponent("collected/local-dataset/youtube/1970-01-01.json")
        _ = try Data(contentsOf: day)
        return (root, file, state, day)
    }

    private func dayFaults() throws -> [Data] {
        let policy = StorageSchemaPolicy(format: "classifier.collected")
        var future = try XCTUnwrap(JSONSerialization.jsonObject(with: policy.wrap(Data("[]".utf8))) as? [String: Any])
        var metadata = try XCTUnwrap(future["storageMetadata"] as? [String: Any])
        metadata["schemaVersion"] = 999; future["storageMetadata"] = metadata
        return [try policy.wrap(Data(#"{"not":"an entry array"}"#.utf8)),
                try JSONSerialization.data(withJSONObject: future), Data("{".utf8)]
    }

    func testSaveRefusesSupportedSchemaWithUndecodableStatePayload() throws {
        let (root, file, state, _) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])
        document["settings"] = "unreadable settings"
        let fault = try JSONSerialization.data(withJSONObject: document)
        try fault.write(to: file.url)
        XCTAssertThrowsError(try file.save(state))
        file.flushSynchronously()
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
    }

    func testLoadNeverSkipsUndecodableOrUnsupportedCollectedDay() throws {
        let (root, file, _, day) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let originalState = try Data(contentsOf: file.url)
        for fault in try dayFaults() {
            try fault.write(to: day)
            XCTAssertThrowsError(try LocalStateFile(url: file.url).load())
            XCTAssertEqual(try Data(contentsOf: day), fault)
            XCTAssertEqual(try Data(contentsOf: file.url), originalState)
        }
    }

    func testFinderMetadataDoesNotBlockHealthyCollectionLoading() throws {
        let (root, file, _, _) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let metadata = root.appendingPathComponent("collected/local-dataset/.DS_Store")
        let original = Data("synthetic Finder metadata".utf8)
        try original.write(to: metadata)
        let loaded = try LocalStateFile(url: file.url).load()
        XCTAssertEqual(loaded.workspaceCatalog.datasets[0].collectedEntries.map(\.id), ["saved"])
        XCTAssertEqual(try Data(contentsOf: metadata), original)
    }

    func testAbsenceRequiresMatchingFoundationAndUnderlyingErrorEvidence() {
        let noEntry = Int(POSIXErrorCode.ENOENT.rawValue)
        let denied = Int(POSIXErrorCode.EACCES.rawValue)
        func wrapped(_ domain: String, _ code: Int, outer: Int = NSFileReadNoSuchFileError) -> NSError {
            NSError(domain: NSCocoaErrorDomain, code: outer,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: domain, code: code)])
        }
        XCTAssertTrue(LocalStateFile.isAbsent(NSError(domain: NSPOSIXErrorDomain, code: noEntry)))
        XCTAssertTrue(LocalStateFile.isAbsent(wrapped(NSPOSIXErrorDomain, noEntry)))
        XCTAssertTrue(LocalStateFile.isAbsent(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)))
        XCTAssertFalse(LocalStateFile.isAbsent(wrapped(NSPOSIXErrorDomain, denied)))
        XCTAssertFalse(LocalStateFile.isAbsent(wrapped(NSPOSIXErrorDomain, noEntry, outer: NSFileReadNoPermissionError)))
        XCTAssertFalse(LocalStateFile.isAbsent(wrapped("unknown-error-domain", noEntry)))
    }

    func testWindowsFoundationMissingPathDoesNotTreatDeniedOrUnavailableDriveAsAbsence() {
        for code in [2, 3, 5, 15, 32] {
            let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: "org.swift.Foundation.WindowsError", code: code)])
            XCTAssertEqual(LocalStateFile.isAbsent(error), code == 2 || code == 3)
        }
    }

    func testCollectedReplacementRefusesUnknownDestinationBeforeSavingState() throws {
        let (root, file, state, day) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let originalState = try Data(contentsOf: file.url)
        var changed = state
        changed.workspaceCatalog.datasets[0].collectedEntries[0].observationCount += 1
        for fault in try dayFaults() {
            try fault.write(to: day)
            XCTAssertThrowsError(try file.save(changed))
            file.flushSynchronously()
            XCTAssertEqual(try Data(contentsOf: day), fault)
            XCTAssertEqual(try Data(contentsOf: file.url), originalState)
        }
    }

    func testRetentionRefusesUnknownCollectedBytesBeforeDeletingAnything() throws {
        let (root, file, state, day) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let originalState = try Data(contentsOf: file.url)
        var pruned = state
        pruned.workspaceCatalog.datasets[0].collectedEntries = []
        for fault in try dayFaults() {
            try fault.write(to: day)
            XCTAssertThrowsError(try file.save(pruned))
            file.flushSynchronously()
            XCTAssertTrue(FileManager.default.fileExists(atPath: day.path))
            if FileManager.default.fileExists(atPath: day.path) {
                XCTAssertEqual(try Data(contentsOf: day), fault)
            }
            XCTAssertEqual(try Data(contentsOf: file.url), originalState)
        }
    }

    #if !os(Windows)
    func testUnreadableCollectionDirectoryIsNotAnEmptyCollection() throws {
        let (root, file, _, day) = try fixture()
        let folder = day.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            file.flushSynchronously(); try? FileManager.default.removeItem(at: root)
        }
        let original = try Data(contentsOf: day)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try LocalStateFile(url: file.url).load())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(try Data(contentsOf: day), original)
    }

    func testUnreadableStateParentDoesNotBecomeAnAbsentDefault() throws {
        let (root, file, state, _) = try fixture()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            file.flushSynchronously(); try? FileManager.default.removeItem(at: root)
        }
        let original = try Data(contentsOf: file.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        XCTAssertThrowsError(try LocalStateFile(url: file.url).load())
        XCTAssertThrowsError(try file.save(state))
        file.flushSynchronously()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        XCTAssertEqual(try Data(contentsOf: file.url), original)
    }
    #endif
}
