import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import VaultClassifierCore

final class LocalStatePublicationTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let file: LocalStateFile
        let coordinator: LocalClassifierCoordinator
        var youtube: URL { root.appendingPathComponent("collected/local-dataset/youtube/1970-01-01.json") }
        var discord: URL { root.appendingPathComponent("collected/local-dataset/discord/1970-01-01.json") }
        func permissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: root.path)
        }
        func cleanup() {
            try? permissions(0o700)
            if let status = file.publicationStatus, status.phase == .unsaved {
                _ = file.retryPendingPublication(generation: status.generation)
            }
            file.flushSynchronously()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("classifier-publication-" + UUID().uuidString)
        let file = LocalStateFile(url: root.appendingPathComponent("state.json"))
        var state = LocalClassifierState()
        state.settings.classificationEnabled = false
        state.settings.maximumConcurrentTaggingRequests = 16
        state.workspaceCatalog.collectionKeepDays = 0
        state.workspaceCatalog.datasets[0].collectedEntries = ["youtube", "discord"].map { platform in
            .init(id: platform + "-saved", platformID: platform, entryID: platform + ":saved",
                  creatorID: platform + ":creator", creatorName: "Saved creator", entryType: "video",
                  title: "Saved title", firstObservedAtMilliseconds: 0, lastObservedAtMilliseconds: 0)
        }
        try file.save(state)
        XCTAssertNil(file.flushSynchronously())
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: SeedPackageLoader.bundled(), stateFile: file)
        XCTAssertNil(file.flushSynchronously())
        return .init(root: root, file: file, coordinator: coordinator)
    }

    private func failSettings(_ f: Fixture, maximum: Int = 17) throws -> LocalStatePublicationStatus {
        try f.permissions(0o500) // Reads/admission succeed; atomic main replacement fails.
        var settings = f.coordinator.snapshot().settings
        settings.maximumConcurrentTaggingRequests = maximum
        try f.coordinator.updateSettings(settings)
        let status = try XCTUnwrap(f.file.flushSynchronously())
        XCTAssertEqual(status.phase, .unsaved)
        XCTAssertNotNil(status.issue)
        XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, maximum)
        return status
    }

    func testAcceptedLateFailureKeepsDraftAndFlushDoesNotRetryIt() throws {
        let f = try fixture(); defer { f.cleanup() }
        let oldBytes = try Data(contentsOf: f.file.url)
        let status = try failSettings(f)
        XCTAssertEqual(try Data(contentsOf: f.file.url), oldBytes)
        XCTAssertEqual(f.coordinator.persistedSnapshot()?.settings.maximumConcurrentTaggingRequests, 16)
        try f.permissions(0o700)
        XCTAssertEqual(f.coordinator.flushPendingPublication(), status)
        XCTAssertEqual(try Data(contentsOf: f.file.url), oldBytes)
        XCTAssertTrue(f.coordinator.retryPendingPublication(generation: status.generation))
        XCTAssertNil(f.coordinator.flushPendingPublication())
        XCTAssertEqual(try LocalStateFile(url: f.file.url).load().settings.maximumConcurrentTaggingRequests, 17)
        XCTAssertFalse(f.coordinator.retryPendingPublication(generation: status.generation))
    }

    func testLaterDraftReplacesFailureWithoutAutomaticRetryAndStaleControlsRefuse() throws {
        let f = try fixture(); defer { f.cleanup() }
        let old = try failSettings(f)
        try f.permissions(0o700)
        var settings = f.coordinator.snapshot().settings
        settings.maximumConcurrentTaggingRequests = 18
        try f.coordinator.updateSettings(settings)
        let latest = try XCTUnwrap(f.coordinator.flushPendingPublication())
        XCTAssertGreaterThan(latest.generation, old.generation)
        XCTAssertEqual(latest.phase, .unsaved)
        XCTAssertEqual(try LocalStateFile(url: f.file.url).load().settings.maximumConcurrentTaggingRequests, 16)
        XCTAssertFalse(f.coordinator.retryPendingPublication(generation: old.generation))
        XCTAssertFalse(try f.coordinator.discardPendingPublication(generation: old.generation))
        XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, 18)
        XCTAssertTrue(f.coordinator.retryPendingPublication(generation: latest.generation))
        XCTAssertNil(f.coordinator.flushPendingPublication())
        XCTAssertEqual(try f.file.load().settings.maximumConcurrentTaggingRequests, 18)
    }

    func testDiscardRepairsPartialDayMainPublicationToLastSuccessfulFullState() throws {
        let f = try fixture(); defer { f.cleanup() }
        let baseline = f.coordinator.snapshot()
        let youtubeBytes = try Data(contentsOf: f.youtube), discordBytes = try Data(contentsOf: f.discord)
        var catalog = baseline.workspaceCatalog
        catalog.datasets[0].collectedEntries.removeAll { $0.platformID == "discord" }
        catalog.datasets[0].collectedEntries[0].title = "Unsaved changed day"
        var added = catalog.datasets[0].collectedEntries[0]
        added.id = "new-day"; added.entryID = "youtube:new-day"
        added.firstObservedAtMilliseconds = 86_400_000
        catalog.datasets[0].collectedEntries.append(added)
        let newDay = f.root.appendingPathComponent("collected/local-dataset/youtube/1970-01-02.json")
        try f.permissions(0o500)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        let status = try XCTUnwrap(f.file.flushSynchronously())
        XCTAssertEqual(status.phase, .unsaved)
        XCTAssertNotEqual(try Data(contentsOf: f.youtube), youtubeBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.discord.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newDay.path))
        XCTAssertEqual(f.coordinator.snapshot().workspaceCatalog, catalog)
        try f.permissions(0o700)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertNil(f.coordinator.publicationStatus)
        XCTAssertEqual(f.coordinator.snapshot(), baseline)
        XCTAssertEqual(try Data(contentsOf: f.youtube), youtubeBytes)
        XCTAssertEqual(try Data(contentsOf: f.discord), discordBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newDay.path))
        XCTAssertEqual(try LocalStateFile(url: f.file.url).load(), baseline)
    }

    func testDiscardRefusalPreservesFutureBytesAndActiveDraft() throws {
        let f = try fixture(); defer { f.cleanup() }
        let healthy = try Data(contentsOf: f.file.url)
        let status = try failSettings(f)
        try f.permissions(0o700)
        let future = Data(#"{"schemaVersion":999999}"#.utf8)
        try future.write(to: f.file.url)
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(try Data(contentsOf: f.file.url), future)
        XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, 17)
        XCTAssertEqual(f.coordinator.publicationStatus?.generation, status.generation)
        try healthy.write(to: f.file.url)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
    }

    func testDiscardValidatesUntouchedCollectedBytesRatherThanOverwritingOrHidingThem() throws {
        let f = try fixture(); defer { f.cleanup() }
        let healthy = try Data(contentsOf: f.youtube)
        let status = try failSettings(f)
        try f.permissions(0o700)
        let malformed = Data("{".utf8)
        try malformed.write(to: f.youtube)
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(try Data(contentsOf: f.youtube), malformed)
        XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, 17)
        try healthy.write(to: f.youtube)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
    }

    func testShutdownFenceDoesNotSealUnsavedStateAndRejectsAllOrdinaryMutationsAfterCleanFlush() throws {
        let f = try fixture(); defer { f.cleanup() }
        let status = try failSettings(f)
        XCTAssertEqual(f.coordinator.beginShutdownIfPublished(), status)
        XCTAssertFalse(f.coordinator.isShuttingDown)
        try f.permissions(0o700)
        XCTAssertTrue(f.coordinator.retryPendingPublication(generation: status.generation))
        XCTAssertNil(f.coordinator.beginShutdownIfPublished())
        XCTAssertTrue(f.coordinator.isShuttingDown)
        let before = f.coordinator.snapshot()
        var settings = before.settings; settings.maximumConcurrentTaggingRequests = 19
        XCTAssertThrowsError(try f.coordinator.updateSettings(settings))
        XCTAssertThrowsError(try f.coordinator.updateWorkspaceCatalog(before.workspaceCatalog))
        XCTAssertThrowsError(try f.coordinator.updateLocalBackupConfiguration(nil))
        XCTAssertEqual(f.coordinator.snapshot(), before)
        XCTAssertNil(f.coordinator.flushPendingPublication())
    }

    func testRapidCoalescingPublishesLatestGenerationOnly() throws {
        let f = try fixture(); defer { f.cleanup() }
        for maximum in 17...40 {
            var settings = f.coordinator.snapshot().settings
            settings.maximumConcurrentTaggingRequests = maximum
            try f.coordinator.updateSettings(settings)
        }
        XCTAssertNil(f.coordinator.flushPendingPublication())
        XCTAssertEqual(try f.file.load().settings.maximumConcurrentTaggingRequests, 40)
        XCTAssertNil(f.coordinator.publicationStatus)
    }

    func testDiscardDropsOnlyUnpublishedAutomaticRecordAndDurableIdentityIsExact() throws {
        let f = try fixture(); defer { f.cleanup() }
        var catalog = f.coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes.append(.init(id: "pending-type", name: "Fixture", treeID: catalog.trees[0].id,
            treeRevision: catalog.trees[0].revision, datasetID: catalog.datasets[0].id,
            datasetRevision: catalog.datasets[0].revision, applicablePlatformIDs: ["youtube"],
            chatGPT: .init(accountID: "fixture", model: "fixture")))
        try f.coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(f.coordinator.flushPendingPublication())
        let record = VideoClassification(classifierTypeID: "pending-type", platformID: "youtube",
            entryID: "youtube:saved", creatorID: "youtube:creator", treeID: catalog.trees[0].id,
            treeRevision: catalog.trees[0].revision, tags: [], source: .model, modelVersion: "fixture")
        catalog.videoClassifications.append(record)
        try f.permissions(0o500)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        let status = try XCTUnwrap(f.file.flushSynchronously())
        XCTAssertTrue(f.coordinator.snapshot().workspaceCatalog.videoClassifications.contains(record))
        XCTAssertFalse(f.coordinator.isVideoClassificationPublished(record))
        XCTAssertFalse(f.coordinator.persistedSnapshot()?.workspaceCatalog.videoClassifications.contains(record) ?? true)
        try f.permissions(0o700)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertFalse(f.coordinator.snapshot().workspaceCatalog.videoClassifications.contains(record))
        catalog = f.coordinator.snapshot().workspaceCatalog
        XCTAssertTrue(catalog.videoClassifications.isEmpty)
        catalog.videoClassifications.append(record)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(f.coordinator.flushPendingPublication())
        XCTAssertTrue(f.coordinator.isVideoClassificationPublished(record))
        var different = record; different.modelVersion = "not-published"
        XCTAssertFalse(f.coordinator.isVideoClassificationPublished(different))
    }

    private func usageRecord(profileID: String) -> ProviderRequestRecord {
        .init(id: "spent-request", profileID: profileID, provider: "openAI", model: "fixture",
              operation: "classification", endpoint: "https://example.invalid", method: "POST",
              statusCode: 200, durationMilliseconds: 1, tokenCount: 42,
              classifierTypeID: "spent-type", outcome: "success")
    }

    func testDiscardRestoresConfigurationWithoutRollingBackSpentUsage() throws {
        let f = try fixture(); defer { f.cleanup() }
        var catalog = f.coordinator.snapshot().workspaceCatalog
        catalog.providerProfiles.append(.init(id: "saved-profile", type: .openAI))
        try f.coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(f.coordinator.flushPendingPublication())
        let originalBindings = catalog.bindings
        let request = usageRecord(profileID: "saved-profile")
        let usage = TokenUsageRecord(id: "spent-tokens", provider: "openAI", model: "fixture", tokenCount: 42, status: "success")
        catalog.providerRequestRecords.append(request); catalog.tokenUsage.append(usage)
        catalog.bindings[0].collectionEnabled.toggle()
        try f.permissions(0o500)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        let status = try XCTUnwrap(f.coordinator.flushPendingPublication())
        try f.permissions(0o700)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        let restored = f.coordinator.snapshot().workspaceCatalog
        XCTAssertEqual(restored.bindings, originalBindings)
        XCTAssertEqual(restored.providerRequestRecords, [request])
        XCTAssertEqual(restored.tokenUsage, [usage])
        XCTAssertEqual(try f.file.load().workspaceCatalog.providerRequestRecords, [request])
        XCTAssertNil(f.coordinator.publicationStatus)
    }

    func testDiscardRefusesToOrphanUsageForANewUnsavedProvider() throws {
        let f = try fixture(); defer { f.cleanup() }
        let before = try Data(contentsOf: f.file.url)
        var catalog = f.coordinator.snapshot().workspaceCatalog
        catalog.providerProfiles.append(.init(id: "new-profile", type: .openAI))
        catalog.providerRequestRecords.append(usageRecord(profileID: "new-profile"))
        try f.permissions(0o500)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        let status = try XCTUnwrap(f.coordinator.flushPendingPublication())
        try f.permissions(0o700)
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.snapshot().workspaceCatalog, catalog)
        XCTAssertEqual(try Data(contentsOf: f.file.url), before)
        XCTAssertEqual(f.coordinator.publicationStatus?.generation, status.generation)
    }

    func testDiscardPackageActivationRestoresTheMatchingVerifiedPackage() throws {
        let f = try fixture(); defer { f.cleanup() }
        let baseline = f.coordinator.snapshot(), checksum = f.coordinator.activeVerifiedPackage.checksum
        var package = try SeedPackageLoader.bundled().package
        package.packageID = "publication-fixture"; package.modelVersion = "publication-fixture-v1"
        let payload = try JSONEncoder().encode(package)
        let manifest = ModelPackageManifest(packageID: package.packageID, releaseSequence: 1,
            releaseVersion: try .init(major: 1, minor: 0, patch: 1), taxonomyVersion: package.taxonomyVersion,
            modelVersion: package.modelVersion, payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
            payloadByteCount: payload.count, publishedAtMilliseconds: 1, signingKeyID: "fixture")
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
        let keyring = try PackageSigningKeyring([.init(keyID: "fixture", publicKey: key.publicKey.rawRepresentation)])
        let verified = try PackageManifestValidator(keyring: keyring).verify(.init(
            signedManifest: .init(manifest: manifest, signature: key.signature(for: PackageManifestCodec.canonicalData(for: manifest))), payload: payload))
        try f.permissions(0o500)
        try f.coordinator.activateVerifiedModelPackage(verified)
        let status = try XCTUnwrap(f.coordinator.flushPendingPublication())
        XCTAssertNotEqual(f.coordinator.activeVerifiedPackage.checksum, checksum)
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        try f.permissions(0o700)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        var expected = baseline
        expected.highestAcceptedSignedRelease = PackageReleaseStamp(manifest: verified.manifest)
        expected.rememberSignedIdentityForRollback(.init(signed: verified))
        XCTAssertEqual(f.coordinator.snapshot(), expected)
        XCTAssertEqual(f.coordinator.activeVerifiedPackage.checksum, checksum)
        XCTAssertThrowsError(try f.coordinator.activateVerifiedModelPackage(verified))
    }

    func testIntactReadOnlyBaselineDiscardsWithoutAnyFileReplacement() throws {
        let f = try fixture(); defer { f.cleanup() }
        let baseline = f.coordinator.snapshot()
        let files = [f.file.url, f.youtube, f.discord]
        let bytes = try files.map { try Data(contentsOf: $0) }
        let identities = try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber }
        let status = try failSettings(f)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.snapshot(), baseline)
        XCTAssertNil(f.coordinator.publicationStatus)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, bytes)
        XCTAssertEqual(try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber }, identities)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: f.root.path)[.posixPermissions] as? NSNumber)?.intValue, 0o500)
    }

    func testIntactImmutableMainDiscardsWithoutTryingToReplaceIt() throws {
        let f = try fixture()
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: f.file.url.path)
            f.cleanup()
        }
        let baseline = f.coordinator.snapshot()
        let bytes = try Data(contentsOf: f.file.url)
        let inode = try FileManager.default.attributesOfItem(atPath: f.file.url.path)[.systemFileNumber] as? NSNumber
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: f.file.url.path)
        var settings = baseline.settings; settings.maximumConcurrentTaggingRequests = 17
        try f.coordinator.updateSettings(settings)
        let status = try XCTUnwrap(f.coordinator.flushPendingPublication())
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.snapshot(), baseline)
        XCTAssertNil(f.coordinator.publicationStatus)
        XCTAssertEqual(try Data(contentsOf: f.file.url), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: f.file.url.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: f.file.url.path)[.immutable] as? Bool, true)
    }

    func testExternalCompleteNamespaceChangesCannotBeAcknowledgedOrOverwrittenByDiscard() throws {
        for change in ["main", "day", "added-day", "removed-day", "orphan-dataset", "added-empty-directory", "removed-collection", "rename", "symlink", "future", "malformed"] {
            let f = try fixture(); defer { f.cleanup() }
            let status = try failSettings(f)
            try f.permissions(0o700)
            switch change {
            case "main":
                var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.file.url)) as? [String: Any])
                var settings = try XCTUnwrap(value["settings"] as? [String: Any])
                settings["maximumConcurrentTaggingRequests"] = 21; value["settings"] = settings
                try JSONSerialization.data(withJSONObject: value).write(to: f.file.url)
            case "day":
                let policy = StorageSchemaPolicy(format: "classifier.collected")
                var entries = try JSONDecoder().decode([CollectedPlatformEntry].self, from: policy.payload(from: Data(contentsOf: f.youtube)))
                entries[0].title = "External edit"
                try policy.wrap(JSONEncoder().encode(entries)).write(to: f.youtube)
            case "added-day":
                try Data(contentsOf: f.youtube).write(to: f.youtube.deletingLastPathComponent().appendingPathComponent("1970-01-02.json"))
            case "removed-day": try FileManager.default.removeItem(at: f.discord)
            case "orphan-dataset":
                let directory = f.root.appendingPathComponent("collected/orphan/youtube")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data(contentsOf: f.youtube).write(to: directory.appendingPathComponent("1970-01-01.json"))
            case "added-empty-directory":
                try FileManager.default.createDirectory(at: f.root.appendingPathComponent("collected/empty"), withIntermediateDirectories: true)
            case "removed-collection":
                try FileManager.default.removeItem(at: f.root.appendingPathComponent("collected"))
            case "rename":
                try FileManager.default.moveItem(at: f.discord.deletingLastPathComponent(), to: f.root.appendingPathComponent("collected/local-dataset/renamed"))
            case "symlink":
                try FileManager.default.removeItem(at: f.discord)
                try FileManager.default.createSymbolicLink(at: f.discord, withDestinationURL: f.youtube)
            case "future": try Data(#"{"storageMetadata":{"schemaVersion":999999}}"#.utf8).write(to: f.youtube)
            default: try Data("{".utf8).write(to: f.youtube)
            }
            let main = try Data(contentsOf: f.file.url)
            XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation), change)
            XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, 17, change)
            XCTAssertEqual(f.coordinator.publicationStatus?.generation, status.generation, change)
            XCTAssertEqual(try Data(contentsOf: f.file.url), main, change)
        }
    }

    func testUnreadableNamespaceIsNotAnAbsentSnapshot() throws {
        let f = try fixture()
        let collection = f.root.appendingPathComponent("collected")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: collection.path); f.cleanup() }
        let status = try failSettings(f)
        try f.permissions(0o700)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: collection.path)
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.publicationStatus?.generation, status.generation)
    }

    func testNoWriteDiscardResetsPartialDayCacheAfterExactBaselineRestoration() throws {
        let f = try fixture(); defer { f.cleanup() }
        let baseline = f.coordinator.snapshot()
        let bytes = try Data(contentsOf: f.youtube)
        var catalog = baseline.workspaceCatalog
        let index = try XCTUnwrap(catalog.datasets[0].collectedEntries.firstIndex { $0.platformID == "youtube" })
        catalog.datasets[0].collectedEntries[index].title = "Changed after exact restoration"
        try f.permissions(0o500)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        let status = try XCTUnwrap(f.coordinator.flushPendingPublication())
        XCTAssertNotEqual(try Data(contentsOf: f.youtube), bytes)
        // An external recovery restores the exact saved bytes, not a different
        // supported payload. The fresh complete proof permits no-write Discard.
        try bytes.write(to: f.youtube, options: .atomic)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.snapshot(), baseline)
        try f.permissions(0o700)
        try f.coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(f.coordinator.flushPendingPublication())
        let reopened = try LocalStateFile(url: f.file.url).load()
        XCTAssertEqual(reopened.workspaceCatalog.datasets[0].collectedEntries.first { $0.platformID == "youtube" }?.title,
                       "Changed after exact restoration")
    }

    func testCompletelyAbsentSavedStoreCanDiscardWithoutCreatingFiles() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("classifier-absent-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let file = LocalStateFile(url: root.appendingPathComponent("state.json"))
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? manager.removeItem(at: root)
        }
        let baseline = try file.load()
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        var draft = baseline; draft.settings.maximumConcurrentTaggingRequests = 17
        try file.save(draft)
        let status = try XCTUnwrap(file.flushSynchronously())
        XCTAssertEqual(try file.discardPendingPublication(generation: status.generation, restoring: { $0 }), baseline)
        XCTAssertNil(file.publicationStatus)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual((try manager.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber)?.intValue, 0o500)
    }

    func testAbsentMainDoesNotEstablishEmptyProofOverOrphanCollectedData() throws {
        let f = try fixture(); defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.file.url)
        // A distinct store path avoids process-local proof from the previous
        // valid fixture; the orphan tree predates this coordinator's load.
        let file = LocalStateFile(url: f.root.appendingPathComponent("other-state.json"))
        try f.permissions(0o500)
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: SeedPackageLoader.bundled(), stateFile: file)
        let status = try XCTUnwrap(file.flushSynchronously())
        XCTAssertThrowsError(try coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.youtube.path))
        try f.permissions(0o700)
        XCTAssertTrue(coordinator.retryPendingPublication(generation: status.generation))
        _ = coordinator.flushPendingPublication()
    }
}
