import Foundation
import XCTest
import VaultClassifierCore
import VaultClassifierBridge
@testable import VaultClassifierResearch
@testable import VaultClassifierApp

@MainActor
final class StorageFailurePresentationTests: XCTestCase {
    func testKnownStorageReasonsUseCatalogsAndUnknownDiagnosticsStayExact() throws {
        let reasons: [(String, String)] = [
            ("Classifier changes could not be saved. Your changes are still available in this session. Retry saving or discard the unsaved changes.", "saveFailure"),
            (try XCTUnwrap(LocalStatePublicationError.unavailablePackage.errorDescription), "packageUnavailable"),
            (try XCTUnwrap(LocalStatePublicationError.accountingRequiresSave.errorDescription), "accountingRequiresSave"),
            (try XCTUnwrap(LocalStatePublicationError.releaseHistoryRequiresSave.errorDescription), "releaseHistoryRequiresSave"),
            (try XCTUnwrap(LocalStatePublicationError.savedDataUnverified.errorDescription), "savedDataUnverified"),
        ]
        for (reason, key) in reasons {
            XCTAssertEqual(VaultClassifierPresentation.localizedStorageIssue(reason) { key, _ in "localized:" + key },
                "localized:classifier.notice.storage." + key)
            XCTAssertEqual(VaultClassifierPresentation.localizedStorageIssue(reason) { _, fallback in fallback }, reason)
        }
        for raw in ["NSCocoaErrorDomain: 513 /private/fixture-用户.json", "Provider-specific error: diagnostic-123", reasons[0].0 + " extra", ""] {
            XCTAssertEqual(VaultClassifierPresentation.localizedStorageIssue(raw) { _, _ in XCTFail("Unknown diagnostics must remain literal"); return "changed" }, raw)
        }
        XCTAssertNil(VaultClassifierPresentation.localizedStorageIssue(nil) { _, _ in XCTFail("Absent issue must remain absent"); return "changed" })
    }

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("storage-presentation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        LocalStateFile.flushAllPendingWrites()
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel() throws -> VaultClassifierViewModel {
        let model = try VaultClassifierViewModel(headlessVaultDirectory: directory)
        XCTAssertNil(model.coordinator?.flushPendingPublication())
        return model
    }

    private func blockAtomicReplacement() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    }

    private func restoreWriting() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    func testLateFailureStaysSeparateFromTransientIssueAndRetriesOnlyCurrentGeneration() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        try blockAtomicReplacement()
        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 3)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        XCTAssertEqual(failed.phase, .unsaved)
        XCTAssertFalse(try XCTUnwrap(model.localState).settings.classificationEnabled)
        model.issue = "Unrelated provider issue"
        model.issue = nil
        model.refreshStoragePublicationStatus()
        XCTAssertEqual(model.storagePublicationStatus, failed)
        XCTAssertEqual((model.mcpSnapshot(section: "storage")?["storage"] as? [String: Any])?["phase"] as? String, "unsaved")

        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 4)
        let newer = try XCTUnwrap(coordinator.publicationStatus)
        XCTAssertGreaterThan(newer.generation, failed.generation)
        XCTAssertFalse(model.retryStoragePublication(generation: failed.generation))
        let staleDiscard = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertFalse(staleDiscard)
        XCTAssertEqual(coordinator.publicationStatus?.generation, newer.generation)
        try restoreWriting()
        XCTAssertTrue(model.retryStoragePublication(generation: newer.generation))
        XCTAssertNil(coordinator.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.storagePublicationStatus)
        let reopened = try makeModel()
        XCTAssertEqual(reopened.localState?.settings.maximumConcurrentTaggingRequests, 4)
    }

    func testDiscardRestoresSavedMeaningAndDoesNotReplayObservedWork() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        let baseline = coordinator.snapshot()
        let item = NativeVideoTagsBatchItem(entryID: "youtube:video:storage0001", creatorID: "youtube:handle:@fixture", title: "Fixture")
        let key = VaultClassifierViewModel.inFlightKey("youtube", item.entryID)
        model.failedCloudClassifications[key] = .init(platform: "youtube", item: item, code: .serviceUnavailable)
        XCTAssertTrue(model.persistFailedClassifications())
        try blockAtomicReplacement()
        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 6)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        try restoreWriting()
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(discarded)
        XCTAssertEqual(model.localState, baseline)
        XCTAssertNil(coordinator.flushPendingPublication())
        XCTAssertNotNil(model.failedCloudClassifications[key])
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        XCTAssertEqual(model.chatGPTStatus.requestsToday, 0)
    }

    func testNotificationRefreshesStorageWithoutWebSceneOrTransientAction() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        var observations = 0
        model.onStorageStateChange = { observations += 1 }
        try blockAtomicReplacement()
        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 3)
        _ = coordinator.flushPendingPublication()
        for _ in 0..<100 where model.storagePublicationStatus?.phase != .unsaved {
            await Task.yield()
        }
        XCTAssertEqual(model.storagePublicationStatus?.phase, .unsaved)
        XCTAssertGreaterThan(observations, 0)
        XCTAssertNil(model.onWebStateChange)
    }

    func testInvalidAndStaleControlsCannotClaimSaveSuccess() throws {
        let model = try makeModel()
        let invalid = model.mcpPerform(action: "retryStoragePublication", data: ["generation": -1])
        XCTAssertNotNil(invalid.issue)
        XCTAssertFalse(model.retryStoragePublication(generation: 999999))
        XCTAssertEqual(model.storageSnapshot["phase"] as? String, "saved")
    }

    func testFailedDiscardExplainsRefusalUntilThisGenerationIsResolved() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        let profileID = "discard-accounting-profile"
        catalog.providerProfiles.append(.init(id: profileID, type: .openAI, credential: "synthetic-fixture-key"))
        try coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(coordinator.flushPendingPublication())
        model.refreshLocalState()
        let baseline = coordinator.snapshot()
        let stateURL = directory.appendingPathComponent("state.json")
        let baselineBytes = try Data(contentsOf: stateURL)
        try blockAtomicReplacement()
        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 6)
        let usage = ProviderRequestRecord(id: "discard-accounting-record", profileID: profileID,
            provider: "openAI", model: "fixture-model", operation: "generateText",
            endpoint: "https://example.invalid/fixture", method: "POST", statusCode: 200,
            durationMilliseconds: 1, tokenCount: 3, outcome: "succeeded")
        // This records a synthetic completed request, without any transport.
        // Discard must retain its accounting, so the restored state differs
        // from the intact disk baseline and genuinely needs a main-file write.
        try model.appendProviderTestRecord(usage)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        XCTAssertEqual(failed.phase, .unsaved)
        XCTAssertEqual(try Data(contentsOf: stateURL), baselineBytes)
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertFalse(discarded)
        let reason = try XCTUnwrap(model.storageActionIssue)
        XCTAssertFalse(reason.isEmpty)
        model.issue = nil
        model.refreshStoragePublicationStatus()
        XCTAssertEqual(model.storageActionIssue, reason)
        XCTAssertEqual(model.storageSnapshot["actionIssue"] as? String, reason)
        XCTAssertEqual(model.storagePublicationStatus?.phase, .unsaved)
        XCTAssertEqual(model.localState?.settings.maximumConcurrentTaggingRequests, 6)
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.providerRequestRecords, [usage])
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.tokenUsage.map(\.tokenCount), [3])
        XCTAssertEqual(try Data(contentsOf: stateURL), baselineBytes)
        try restoreWriting()
        let recovered = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(recovered)
        XCTAssertNil(model.storageActionIssue)
        XCTAssertNil(model.storagePublicationStatus)
        XCTAssertEqual(model.localState?.settings, baseline.settings)
        XCTAssertEqual(model.localState?.workspaceCatalog.providerRequestRecords, [usage])
        XCTAssertEqual(model.localState?.workspaceCatalog.tokenUsage.map(\.tokenCount), [3])
        let reopened = try makeModel()
        XCTAssertEqual(reopened.localState?.settings, baseline.settings)
        XCTAssertEqual(reopened.localState?.workspaceCatalog.providerRequestRecords, [usage])
        XCTAssertEqual(reopened.localState?.workspaceCatalog.tokenUsage.map(\.tokenCount), [3])
    }

    func testDiscardIntactReadOnlyBaselineRestoresSessionWithoutReplacingFiles() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        let baseline = coordinator.snapshot()
        let stateURL = directory.appendingPathComponent("state.json")
        let baselineBytes = try Data(contentsOf: stateURL)
        let baselineAttributes = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        let baselineNames = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        try blockAtomicReplacement()
        model.saveClassificationSettings(enabled: false, maximumConcurrentTaggingRequests: 6)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        XCTAssertEqual(failed.phase, .unsaved)
        XCTAssertEqual(try Data(contentsOf: stateURL), baselineBytes)
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(discarded, "An intact saved baseline needs no replacement to discard a session-only edit")
        XCTAssertEqual(model.localState, baseline)
        XCTAssertNil(model.storageActionIssue)
        XCTAssertNil(model.storagePublicationStatus)
        XCTAssertNil(coordinator.flushPendingPublication())
        XCTAssertEqual(try Data(contentsOf: stateURL), baselineBytes)
        let afterAttributes = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        XCTAssertEqual(afterAttributes[.systemFileNumber] as? NSNumber, baselineAttributes[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(afterAttributes[.modificationDate] as? Date, baselineAttributes[.modificationDate] as? Date)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), baselineNames)
        let rootAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((rootAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o500,
            "Discard must not repair permissions just to accept an intact baseline")
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(model.chatGPTStatus.requestsToday, 0)
    }

    func testUnsavedCachedResultCannotRetireFailureBeforeDiscardOrDurableRetry() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        let tree = TagTreeAsset(id: "storage-tree", name: "Topics", nodes: [.init(id: "games", name: "Games")])
        let dataset = try XCTUnwrap(catalog.datasets.first)
        catalog.trees.append(tree)
        catalog.classifierTypes.append(.init(id: "storage-type", name: "Fixture", treeID: tree.id,
            treeRevision: tree.revision, datasetID: dataset.id, datasetRevision: dataset.revision,
            applicablePlatformIDs: ["youtube"]))
        try coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(coordinator.flushPendingPublication())
        let item = NativeVideoTagsBatchItem(entryID: "youtube:video:storage0002", creatorID: "youtube:handle:@fixture", title: "Games")
        let key = VaultClassifierViewModel.inFlightKey("youtube", item.entryID)
        model.failedCloudClassifications[key] = .init(platform: "youtube", item: item, code: .serviceUnavailable)
        XCTAssertTrue(model.persistFailedClassifications())
        let failureBytes = try Data(contentsOf: directory.appendingPathComponent("classification-failures.json"))
        catalog.videoClassifications.append(.init(classifierTypeID: "storage-type", platformID: "youtube",
            entryID: item.entryID, creatorID: item.creatorID, treeID: tree.id, treeRevision: tree.revision,
            tags: [.init(tagID: "games", confidence: 5)], source: .humanCorrected, modelVersion: "human"))
        try blockAtomicReplacement()
        try coordinator.updateWorkspaceCatalog(catalog)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        XCTAssertNotNil(coordinator.cachedVideoTags(platformID: "youtube", entryID: item.entryID))
        XCTAssertFalse(model.retireDurablyResolvedFailure(platformID: "youtube", entryID: item.entryID))
        XCTAssertNotNil(model.failedCloudClassifications[key])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("classification-failures.json")), failureBytes)
        try restoreWriting()
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(discarded)
        XCTAssertNil(coordinator.cachedVideoTags(platformID: "youtube", entryID: item.entryID))
        XCTAssertNotNil(model.failedCloudClassifications[key])
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        try coordinator.updateWorkspaceCatalog(catalog)
        XCTAssertNil(coordinator.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
    }

    func testDiscardRestoresLiveClientLimitsAfterOlderQueuedSettersWithoutChangingUsage() async throws {
        let model = try makeModel()
        let coordinator = try XCTUnwrap(model.coordinator)
        let accountRoot = directory.appendingPathComponent("ChatGPT")
        try VaultPrivateFile.createDirectory(at: accountRoot)
        let credential: [String: Any] = ["schemaVersion": 1, "clientID": "oaiapp_storage_fixture",
            "subject": "storage-subject", "email": "storage@example.invalid", "accessToken": "fixture-access",
            "refreshToken": "fixture-refresh", "idToken": "fixture-id", "scopes": [ChatGPTPlanProtocol.requiredPlanScope],
            "expiresAt": Date().addingTimeInterval(3_600).timeIntervalSinceReferenceDate]
        try JSONSerialization.data(withJSONObject: credential).write(to: accountRoot.appendingPathComponent("account.json"))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let usage = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
            "day": formatter.string(from: Date()), "requests": 1])
        let usageURL = accountRoot.appendingPathComponent("usage.json")
        try usage.write(to: usageURL)
        let chat = try ChatGPTAccountClient(directory: accountRoot, dailyRequestLimit: 1,
            maximumConcurrentClassifications: 2, http: .init { _, _ in
                XCTFail("Restored daily cap must refuse before fake HTTP dispatch")
                throw URLError(.badServerResponse)
            })
        let api = APIKeyClassificationClient(profiles: { _ in nil }, maximumConcurrentClassifications: 2)
        model.chatGPTClient = chat
        model.apiKeyClassificationClient = api
        try model.saveChatGPTUsageLimit(1)
        model.saveClassificationSettings(enabled: true, maximumConcurrentTaggingRequests: 2)
        await model.clientSettingsTask?.value
        XCTAssertNil(coordinator.flushPendingPublication())
        try blockAtomicReplacement()
        try model.saveChatGPTUsageLimit(nil)
        model.saveClassificationSettings(enabled: true, maximumConcurrentTaggingRequests: 7)
        await model.clientSettingsTask?.value
        let draftLimit = await chat.classificationConcurrencyLimit()
        XCTAssertEqual(draftLimit, 7)
        // Leave an older setter queued when Discard enqueues the restored state.
        model.saveClassificationSettings(enabled: true, maximumConcurrentTaggingRequests: 9)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        try restoreWriting()
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(discarded)
        let restoredChatLimit = await chat.classificationConcurrencyLimit()
        let restoredAPILimit = await api.classificationConcurrencyLimit()
        XCTAssertEqual(restoredChatLimit, 2)
        XCTAssertEqual(restoredAPILimit, 2)
        XCTAssertEqual(model.localState?.settings.chatGPTDailyRequestLimit, 1)
        let status = await chat.status()
        do {
            _ = try await chat.generateForRule(configuration: .init(accountID: status.accountID, model: "gpt-5"),
                input: RuleAIInput(payload: #"{"model":"chatgpt:gpt-5","prompt":"fixture"}"#))
            XCTFail("Saved daily cap should still apply")
        } catch {
            XCTAssertEqual(error as? CloudClassificationError, .usageLimit)
        }
        XCTAssertEqual(try Data(contentsOf: usageURL), usage)
        await chat.shutdown()
        await api.shutdown()
    }
}
