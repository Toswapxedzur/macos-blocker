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
        XCTAssertThrowsError(try f.coordinator.discardPendingPublication(generation: status.generation))
        XCTAssertEqual(f.coordinator.snapshot().settings.maximumConcurrentTaggingRequests, 17)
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
        try f.permissions(0o700)
        XCTAssertTrue(try f.coordinator.discardPendingPublication(generation: status.generation))
        var expected = baseline
        expected.highestAcceptedSignedRelease = PackageReleaseStamp(manifest: verified.manifest)
        expected.rememberSignedIdentityForRollback(.init(signed: verified))
        XCTAssertEqual(f.coordinator.snapshot(), expected)
        XCTAssertEqual(f.coordinator.activeVerifiedPackage.checksum, checksum)
        XCTAssertThrowsError(try f.coordinator.activateVerifiedModelPackage(verified))
    }
}
