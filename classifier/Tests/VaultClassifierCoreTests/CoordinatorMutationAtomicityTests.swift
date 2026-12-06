import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import VaultClassifierCore

private final class MutationAtomicityProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func record() { lock.withLock { stored += 1 } }
    var count: Int { lock.withLock { stored } }
}

private struct MutationAtomicityEngine: ClassificationEngine {
    let modelVersion = "atomicity-fixture"
    let probe: MutationAtomicityProbe
    func classify(_ request: LLMClassificationRequest) async throws -> LLMClassificationResult {
        probe.record()
        return .init(tags: [.init(name: "Games", confidence: 5)])
    }
}

final class CoordinatorMutationAtomicityTests: XCTestCase {
    private func fixture(withType: Bool = false) throws -> (URL, LocalStateFile, LocalClassifierCoordinator, URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coordinator-mutation-" + UUID().uuidString)
        let file = LocalStateFile(url: root.appendingPathComponent("state.json"))
        var state = LocalClassifierState()
        state.settings.classificationEnabled = withType
        state.workspaceCatalog.collectionKeepDays = 0
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        state.workspaceCatalog.datasets[0].collectedEntries = [
            .init(id: "control-youtube", platformID: "youtube", entryID: "control-youtube", creatorID: "control-creator", creatorName: "Control", entryType: "video", title: "Other platform must stay", firstObservedAtMilliseconds: now, lastObservedAtMilliseconds: now),
            .init(id: "atomicity-discord-entry", platformID: "discord", entryID: "atomicity-discord-entry", creatorID: "atomicity-fixture-server", creatorName: "Synthetic fixture", entryType: "post", title: "Synthetic collected writer fixture", firstObservedAtMilliseconds: now, lastObservedAtMilliseconds: now)
        ]
        if withType {
            let tree = TagTreeAsset(id: "atomicity-tree", name: "Topics", nodes: [.init(id: "atomicity-tag", name: "Games")])
            state.workspaceCatalog.trees.append(tree)
            let dataset = state.workspaceCatalog.datasets[0]
            state.workspaceCatalog.classifierTypes = [.init(id: "atomicity-type", name: "Fixture", treeID: tree.id,
                treeRevision: tree.revision, datasetID: dataset.id, datasetRevision: dataset.revision,
                applicablePlatformIDs: ["youtube"], chatGPT: .init(accountID: "fixture", model: "fixture"))]
        }
        try state.workspaceCatalog.validate()
        try file.save(state)
        file.flushSynchronously()
        let day = String(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(now) / 1000)).prefix(10))
        let discord = root.appendingPathComponent("collected/local-dataset/discord/" + day + ".json")
        let youtube = root.appendingPathComponent("collected/local-dataset/youtube/" + day + ".json")
        let coordinator = try LocalClassifierCoordinator(verifiedPackage: SeedPackageLoader.bundled(), stateFile: file)
        file.flushSynchronously()
        return (root, file, coordinator, discord, youtube)
    }

    func testSupportedManualFixtureAndClearPreserveOtherPlatform() throws {
        let (root, file, coordinator, discord, youtube) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let oldYouTube = try Data(contentsOf: youtube)
        let original = coordinator.snapshot()
        XCTAssertEqual(original.workspaceCatalog.datasets[0].collectedEntries.count, 2)
        var catalog = original.workspaceCatalog
        XCTAssertTrue(catalog.clearCollectedEntries("discord"))
        try coordinator.updateWorkspaceCatalog(catalog)
        file.flushSynchronously()
        XCTAssertFalse(FileManager.default.fileExists(atPath: discord.path))
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.bindings, original.workspaceCatalog.bindings)
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.datasets[0].collectedEntries.map(\.platformID), ["youtube"])
    }

    private func refusal(future: Bool) throws {
        let (root, file, coordinator, discord, youtube) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let healthy = try Data(contentsOf: discord)
        let oldYouTube = try Data(contentsOf: youtube)
        var fault = Data("{".utf8)
        if future {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: healthy) as? [String: Any])
            var metadata = try XCTUnwrap(object["storageMetadata"] as? [String: Any])
            metadata["schemaVersion"] = 999999
            object["storageMetadata"] = metadata
            fault = try JSONSerialization.data(withJSONObject: object)
        }
        try fault.write(to: discord)
        let before = coordinator.snapshot()
        let stateBytes = try Data(contentsOf: file.url)
        var cleared = before.workspaceCatalog
        XCTAssertTrue(cleared.clearCollectedEntries("discord"))
        XCTAssertThrowsError(try coordinator.updateWorkspaceCatalog(cleared))
        file.flushSynchronously()
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(try Data(contentsOf: file.url), stateBytes)
        XCTAssertEqual(try Data(contentsOf: discord), fault)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        try healthy.write(to: discord)
        try coordinator.updateWorkspaceCatalog(cleared)
        file.flushSynchronously()
        XCTAssertFalse(FileManager.default.fileExists(atPath: discord.path))
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
    }

    private func backupRefusal(future: Bool) throws {
        let (root, file, coordinator, discord, youtube) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        file.flushSynchronously()
        let before = coordinator.snapshot()
        let oldDiscord = try Data(contentsOf: discord)
        let oldYouTube = try Data(contentsOf: youtube)
        var fault = Data("{".utf8)
        if future {
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])
            document["schemaVersion"] = 999999
            var metadata = try XCTUnwrap(document["storageMetadata"] as? [String: Any])
            metadata["schemaVersion"] = 999999
            document["storageMetadata"] = metadata
            fault = try JSONSerialization.data(withJSONObject: document)
        }
        try fault.write(to: file.url)
        let attempted = LocalBackupConfiguration(isEnabled: false, directoryPath: root.appendingPathComponent("Backups").path)
        XCTAssertThrowsError(try coordinator.updateLocalBackupConfiguration(attempted))
        file.flushSynchronously()
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
        XCTAssertEqual(try Data(contentsOf: discord), oldDiscord)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
    }

    func testFutureStateRefusesBackupConfigurationWithoutChangingCache() throws { try backupRefusal(future: true) }
    func testMalformedStateRefusesBackupConfigurationWithoutChangingCache() throws { try backupRefusal(future: false) }

    private func poisonState(_ file: LocalStateFile, future: Bool) throws -> (Data, Data) {
        file.flushSynchronously()
        let healthy = try Data(contentsOf: file.url)
        var fault = Data("{".utf8)
        if future {
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: healthy) as? [String: Any])
            document["schemaVersion"] = 999999
            var metadata = try XCTUnwrap(document["storageMetadata"] as? [String: Any])
            metadata["schemaVersion"] = 999999
            document["storageMetadata"] = metadata
            fault = try JSONSerialization.data(withJSONObject: document)
        }
        try fault.write(to: file.url)
        return (healthy, fault)
    }

    private func collectionRefusal(future: Bool) throws {
        let (root, file, coordinator, discord, youtube) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let before = coordinator.snapshot(), pruneBefore = coordinator.lastCollectionPrune
        let oldDiscord = try Data(contentsOf: discord), oldYouTube = try Data(contentsOf: youtube)
        let (healthy, fault) = try poisonState(file, future: future)
        let entry = EntryEvidence(platform: "youtube", entryID: "youtube:video:atomicity-new", sourceID: "youtube:channel:atomicity", surface: .feed,
            evidence: .init(title: "Synthetic collected entry", metadata: ["entryType": .string("video")]))
        XCTAssertThrowsError(try coordinator.collectPlatformEntry(entry))
        file.flushSynchronously()
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(coordinator.lastCollectionPrune, pruneBefore)
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
        XCTAssertEqual(try Data(contentsOf: discord), oldDiscord)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        try healthy.write(to: file.url)
        XCTAssertTrue(try coordinator.collectPlatformEntry(entry))
        file.flushSynchronously()
        XCTAssertGreaterThan(coordinator.lastCollectionPrune, pruneBefore)
        XCTAssertTrue(coordinator.snapshot().workspaceCatalog.datasets[0].collectedEntries.contains { $0.entryID == entry.entryID })
    }

    private func correctionRefusal(future: Bool) throws {
        let (root, file, coordinator, discord, youtube) = try fixture(withType: true)
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let callbacks = MutationAtomicityProbe()
        coordinator.setOnVideoReclassified { _, _, _ in callbacks.record() }
        let before = coordinator.snapshot()
        let oldDiscord = try Data(contentsOf: discord), oldYouTube = try Data(contentsOf: youtube)
        let (healthy, fault) = try poisonState(file, future: future)
        XCTAssertThrowsError(try coordinator.submitCorrection(classifierTypeID: "atomicity-type", platformID: "youtube",
            entryID: "control-youtube", correctTagIDs: ["atomicity-tag"], note: "Private fixture correction"))
        file.flushSynchronously()
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(callbacks.count, 0)
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
        XCTAssertEqual(try Data(contentsOf: discord), oldDiscord)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        try healthy.write(to: file.url)
        let projection = try coordinator.submitCorrection(classifierTypeID: "atomicity-type", platformID: "youtube",
            entryID: "control-youtube", correctTagIDs: ["atomicity-tag"], note: "Private fixture correction")
        file.flushSynchronously()
        XCTAssertEqual(projection.tags.map(\.id), ["atomicity-tag"])
        XCTAssertEqual(callbacks.count, 1)
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.videoClassifications.first?.source, .humanCorrected)
    }

    private func classificationRefusal(future: Bool) async throws {
        let (root, file, coordinator, discord, youtube) = try fixture(withType: true)
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let probe = MutationAtomicityProbe()
        coordinator.setFixtureEngine(MutationAtomicityEngine(probe: probe))
        let before = coordinator.snapshot()
        let oldDiscord = try Data(contentsOf: discord), oldYouTube = try Data(contentsOf: youtube)
        let (healthy, fault) = try poisonState(file, future: future)
        do {
            _ = try await coordinator.classifyVideo(platformID: "youtube", entryID: "control-youtube", creatorID: "control-creator", title: "Games")
            XCTFail("Expected storage refusal")
        } catch {}
        file.flushSynchronously()
        XCTAssertEqual(probe.count, 1)
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
        XCTAssertEqual(try Data(contentsOf: discord), oldDiscord)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        try healthy.write(to: file.url)
        let projection = try await coordinator.classifyVideo(platformID: "youtube", entryID: "control-youtube", creatorID: "control-creator", title: "Games")
        file.flushSynchronously()
        XCTAssertEqual(projection.tags.map(\.id), ["atomicity-tag"])
        XCTAssertEqual(probe.count, 2)
    }

    private func verifiedPackage(sequence: Int64) throws -> VerifiedModelPackage {
        var package = try SeedPackageLoader.bundled().package
        package.packageID = "atomicity-model-\(sequence)"
        package.modelVersion = "atomicity-model-v\(sequence)"
        let payload = try JSONEncoder().encode(package)
        let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let manifest = ModelPackageManifest(packageID: package.packageID, releaseSequence: sequence,
            releaseVersion: try .init(major: 1, minor: 0, patch: Int(sequence)), taxonomyVersion: package.taxonomyVersion,
            modelVersion: package.modelVersion, payloadSHA256: checksum, payloadByteCount: payload.count,
            publishedAtMilliseconds: sequence, signingKeyID: "atomicity-fixture-key")
        // Deterministic, test-only material: never a product or account signing key.
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
        let signature = try signer.signature(for: PackageManifestCodec.canonicalData(for: manifest))
        let keyring = try PackageSigningKeyring([.init(keyID: manifest.signingKeyID, publicKey: signer.publicKey.rawRepresentation)])
        return try PackageManifestValidator(keyring: keyring).verify(.init(
            signedManifest: .init(manifest: manifest, signature: signature), payload: payload))
    }

    private func packageRefusal(future: Bool, rollback: Bool) throws {
        let (root, file, coordinator, discord, youtube) = try fixture()
        defer { file.flushSynchronously(); try? FileManager.default.removeItem(at: root) }
        let first = try verifiedPackage(sequence: 1), second = try verifiedPackage(sequence: 2)
        if rollback {
            try coordinator.activateVerifiedModelPackage(first)
            try coordinator.activateVerifiedModelPackage(second)
        }
        file.flushSynchronously()
        let before = coordinator.snapshot(), activeChecksum = coordinator.activeVerifiedPackage.checksum
        let oldDiscord = try Data(contentsOf: discord), oldYouTube = try Data(contentsOf: youtube)
        let (healthy, fault) = try poisonState(file, future: future)
        if rollback { XCTAssertThrowsError(try coordinator.activateRecordedRollbackModelPackage(first)) }
        else { XCTAssertThrowsError(try coordinator.activateVerifiedModelPackage(second)) }
        file.flushSynchronously()
        XCTAssertEqual(coordinator.snapshot(), before)
        XCTAssertEqual(coordinator.activeVerifiedPackage.checksum, activeChecksum)
        XCTAssertEqual(try Data(contentsOf: file.url), fault)
        XCTAssertEqual(try Data(contentsOf: discord), oldDiscord)
        XCTAssertEqual(try Data(contentsOf: youtube), oldYouTube)
        try healthy.write(to: file.url)
        if rollback {
            try coordinator.activateRecordedRollbackModelPackage(first)
            XCTAssertEqual(coordinator.snapshot().highestAcceptedSignedRelease, before.highestAcceptedSignedRelease)
            XCTAssertEqual(coordinator.activeVerifiedPackage.checksum, first.seedPackage.checksum)
        } else {
            try coordinator.activateVerifiedModelPackage(second)
            XCTAssertEqual(coordinator.snapshot().highestAcceptedSignedRelease, PackageReleaseStamp(manifest: second.manifest))
            XCTAssertEqual(coordinator.activeVerifiedPackage.checksum, second.seedPackage.checksum)
        }
        file.flushSynchronously()
    }

    func testFutureStateRefusesCollectionWithoutChangingCacheOrPruneGate() throws { try collectionRefusal(future: true) }
    func testMalformedStateRefusesCollectionWithoutChangingCacheOrPruneGate() throws { try collectionRefusal(future: false) }
    func testFutureStateRefusesCorrectionWithoutPublishing() throws { try correctionRefusal(future: true) }
    func testMalformedStateRefusesCorrectionWithoutPublishing() throws { try correctionRefusal(future: false) }
    func testFutureStateRefusesClassificationWithoutChangingCache() async throws { try await classificationRefusal(future: true) }
    func testMalformedStateRefusesClassificationWithoutChangingCache() async throws { try await classificationRefusal(future: false) }
    func testFutureStateRefusesPackageActivationWithoutConsumingRelease() throws { try packageRefusal(future: true, rollback: false) }
    func testMalformedStateRefusesPackageActivationWithoutConsumingRelease() throws { try packageRefusal(future: false, rollback: false) }
    func testFutureStateRefusesRecordedRollbackWithoutChangingHistory() throws { try packageRefusal(future: true, rollback: true) }
    func testMalformedStateRefusesRecordedRollbackWithoutChangingHistory() throws { try packageRefusal(future: false, rollback: true) }

    func testFutureDayClearRefusesAndPreservesCachedData() throws { try refusal(future: true) }
    func testMalformedDayClearRefusesAndPreservesCachedData() throws { try refusal(future: false) }
}
