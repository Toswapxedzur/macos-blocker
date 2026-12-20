import Foundation
import XCTest
import VaultClassifierCore
import VaultClassifierBridge
import VaultClassifierResearch
@testable import VaultClassifierApp

private actor RecoveryFixtureEngine: BatchClassificationEngine {
    nonisolated let modelVersion = "recovery-fixture/v1"
    private var failure: (any Error)?
    private var empty: Bool
    private(set) var calls = 0
    private(set) var observed: [LLMClassificationRequest] = []
    private let firstEntered: XCTestExpectation?
    private var continuation: CheckedContinuation<Void, Never>?

    init(failure: (any Error)? = nil, empty: Bool = false, firstEntered: XCTestExpectation? = nil) {
        self.failure = failure
        self.empty = empty
        self.firstEntered = firstEntered
    }
    func setFailure(_ error: (any Error)?) { failure = error }
    func release() { continuation?.resume(); continuation = nil }
    func classify(_ request: LLMClassificationRequest) async throws -> LLMClassificationResult {
        try await classifyBatch([request])[0]
    }
    func classifyBatch(_ requests: [LLMClassificationRequest]) async throws -> [LLMClassificationResult] {
        calls += requests.count
        observed = requests
        if calls == 1, let firstEntered {
            await withCheckedContinuation { continuation = $0; firstEntered.fulfill() }
        }
        if let failure { throw failure }
        return requests.map { _ in empty ? .init(tags: []) : .init(tags: [.init(name: "Games", confidence: 5)]) }
    }
}

@MainActor
final class RecoveryFixtureHub: SharedHubConnection {
    var onRequest: ((SharedHubClient.Request) -> SharedHubClient.Reply)?
    var onStateChange: (() -> Void)?
    var items: [NativeVideoTagsBatchResponseItem] = []
    var onUpdate: ((NativeVideoTagsBatchResponseItem) -> Void)?
    func disconnect() {}
    func broadcast(operation: String, body: Any) {
        guard operation == SharedBrowserBridgeOperation.videoTagsUpdatedBroadcast,
              let data = try? JSONSerialization.data(withJSONObject: body),
              let broadcast = try? JSONDecoder().decode(NativeVideoTagsBroadcast.self, from: data) else { return }
        for item in broadcast.items { items.append(item); onUpdate?(item) }
    }
}

/// Uses the actual bridge/coordinator/coalescer with injected transport outcomes.
/// No account, network, model, GUI, or production state is touched.
@MainActor
final class ClassificationRecoveryTests: XCTestCase {
    func testBuild39InterruptedReservationsResumeOnlyOnObservation() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        let items = [item, unseen] + (0..<38).map { i in
            NativeVideoTagsBatchItem(entryID: String(format: "youtube:video:v%010d",i), creatorID: item.creatorID, title: "Games")
        }
        for row in items {
            let k = VaultClassifierViewModel.inFlightKey("youtube", row.entryID)
            model.failedCloudClassifications[k] = .init(platform: "youtube", item: row,
                code: .serviceUnavailable, retryWhenSeen: false, retryWithoutDispatch: false)
        }
        XCTAssertTrue(model.persistFailedClassifications())
        await model.shutdown()
        let (next, _) = try makeModel(engine)
        next.runPendingClassificationRecovery(now: .distantFuture)
        XCTAssertTrue(next.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(next.inFlightVideoClassifications.isEmpty)
        for _ in 0..<5 { XCTAssertTrue(try pull(next).pending) }
        XCTAssertEqual(next.pendingCloudClassifications.count, 1)
        try await awaitDrain(next) { next.runPendingClassificationRecovery(now: .distantFuture) }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNil(next.coordinator?.flushPendingPublication())
        next.refreshStoragePublicationStatus()
        XCTAssertNil(next.failedCloudClassifications[key])
        XCTAssertEqual(next.failedCloudClassifications.count, 39)
    }

    func testLegacyRetryStillResumesOnOrdinaryLookupAfterExplicitRepair() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        model.failedCloudClassifications[key] = .init(platform: "youtube", item: item,
            code: .serviceUnavailable, retryWhenSeen: false, retryWithoutDispatch: false)
        await model.resumeChatGPTClassificationsForVisibleEntries()
        await model.shutdown()
        let (next, _) = try makeModel(engine)
        XCTAssertTrue(next.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(try pull(next).pending)
        XCTAssertEqual(next.pendingCloudClassifications.count, 1)
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
    }

    func testChatGPTCooldownCannotTriggerAnAPIKeyRequestAfterProviderSwitch() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, _) = try makeModel(engine)
        try await awaitDrain(model) { _ = try pull(model) }
        XCTAssertEqual(model.pendingCloudClassifications.count, 1)
        await model.resumeChatGPTClassificationsForVisibleEntries()
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        try configureAPIModelPicker(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "api:fixture-api:gpt-6-luna", reasoningEffort: .low)
        model.runPendingClassificationRecovery(now: .distantFuture)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .connectionIssue)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testMissingAnswerSurvivesQueuedQuitWithoutDuplicatingCalls() async throws {
        let engine = RecoveryFixtureEngine(failure: ChatGPTClassificationFailure(
            underlying: URLError(.networkConnectionLost), dispatched: true))
        let (model, _) = try makeModel(engine)
        try await awaitDrain(model) { _ = try pull(model) }
        XCTAssertEqual(model.failedCloudClassifications[key]?.retryWithoutDispatch, false)
        XCTAssertEqual(model.pendingCloudClassifications.count, 1)
        model.runPendingClassificationRecovery(now: .distantFuture)
        XCTAssertTrue(model.inFlightVideoClassifications.contains(key))
        await model.shutdown()
        await engine.setFailure(nil)
        let (next, _) = try makeModel(engine)
        let before = await engine.calls
        XCTAssertEqual(before, 1)
        XCTAssertTrue(next.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(try pull(next).pending)
        try await awaitDrain(next) { next.runPendingClassificationRecovery(now: .distantFuture) }
        XCTAssertFalse(try pull(next).pending)
        let calls = await engine.calls
        XCTAssertEqual(calls, 2)
    }

    private var directory: URL!
    private var models: [VaultClassifierViewModel] = []
    private let item = NativeVideoTagsBatchItem(entryID: "youtube:video:recover0001",
        creatorID: "youtube:handle:@fixture", title: "Games recovery")
    private let unseen = NativeVideoTagsBatchItem(entryID: "youtube:video:unseen00001",
        creatorID: "youtube:handle:@fixture", title: "Games unseen")

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vault-recovery-\(UUID().uuidString)")
    }
    override func tearDown() async throws {
        for model in models { await model.shutdown() }
        models.removeAll()
        LocalStateFile.flushAllPendingWrites()
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel(_ engine: RecoveryFixtureEngine, location: URL? = nil) throws -> (VaultClassifierViewModel, RecoveryFixtureHub) {
        let model = try VaultClassifierViewModel(headlessVaultDirectory: location ?? directory)
        models.append(model)
        let coordinator = try XCTUnwrap(model.coordinator)
        if !coordinator.hasClassifierTypes(platformID: "youtube") {
            var catalog = WorkspaceCatalog.starter()
            let tree = TagTreeAsset(id: "recovery-tree", name: "Topics", nodes: [.init(id: "games", name: "Games")])
            catalog.trees.append(tree)
            let dataset = try XCTUnwrap(catalog.datasets.first)
            catalog.classifierTypes.append(.init(id: "recovery-type", name: "YouTube", treeID: tree.id,
                treeRevision: tree.revision, datasetID: dataset.id, datasetRevision: dataset.revision,
                applicablePlatformIDs: ["youtube"], chatGPT: .init(accountID: "fixture", model: "fixture")))
            try coordinator.updateWorkspaceCatalog(catalog)
            for item in [item, unseen] {
                try coordinator.collectPlatformEntry(.init(platform: "youtube", entryID: item.entryID,
                    sourceID: item.creatorID, surface: .feed, evidence: .init(title: item.title)))
            }
        }
        coordinator.setFixtureEngine(engine)
        let hub = RecoveryFixtureHub()
        model.sharedHubClient = hub
        model.refreshLocalState()
        return (model, hub)
    }

    private var key: String { VaultClassifierViewModel.inFlightKey("youtube", item.entryID) }
    private func neverDispatched(retryAt: Date? = nil) -> ChatGPTClassificationFailure {
        .init(underlying: URLError(.notConnectedToInternet), dispatched: false, retryAt: retryAt)
    }
    private func malformed() -> ChatGPTClassificationFailure {
        .init(underlying: CloudClassificationError.invalidOutput, dispatched: true)
    }
    private func pull(_ model: VaultClassifierViewModel, _ value: NativeVideoTagsBatchItem? = nil,
                      newAppearance: Bool = false) throws -> NativeVideoTagsResponse {
        let value = value ?? item
        let request = NativeVideoTagsRequest(platformID: "youtube", entryID: value.entryID,
            creatorID: value.creatorID, title: value.title, summary: value.summary, text: value.text,
            entryType: value.entryType, newAppearance: newAppearance)
        let reply = model.handleSharedHubRequest(.init(sourcePeerID: "fixture-browser", requestID: UUID().uuidString,
            operation: .videoTags, bodyData: try JSONEncoder().encode(request)))
        XCTAssertNil(reply.error)
        return try JSONDecoder().decode(NativeVideoTagsResponse.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(reply.body)))
    }
    private func awaitDrain(_ model: VaultClassifierViewModel, perform action: () throws -> Void) async throws {
        let idle = expectation(description: "Classification queue settled")
        model.classificationCoalescer.onIdle = { idle.fulfill() }
        try action()
        await fulfillment(of: [idle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
    }

    private func configureModelPicker(_ model: VaultClassifierViewModel) throws {
        model.chatGPTStatus.accountID = "fixture"
        model.chatGPTStatus.planUsageEnabled = true
        model.chatGPTStatus.models = try ChatGPTPlanProtocol.parseModels(Data(
            #"{"models":[{"slug":"gpt-6-luna","display_name":"Fixture","visibility":"list"}]}"#.utf8))
    }

    private func configureAPIModelPicker(_ model: VaultClassifierViewModel) throws {
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        if !catalog.providerProfiles.contains(where: { $0.id == "fixture-api" }) {
            catalog.providerProfiles.append(.init(id: "fixture-api", type: .openAI, credential: "fake-fixture-key"))
            try coordinator.updateWorkspaceCatalog(catalog)
        }
        model.providerModelCatalogs["fixture-api"] = [.init(identifier: "gpt-6-luna")]
    }

    private func assertStatePreservedAfterRestart(_ model: VaultClassifierViewModel, before: LocalClassifierState) throws {
        var reopened = try XCTUnwrap(model.coordinator).snapshot()
        // Existing startup reconciliation refreshes type edit clocks. Compare
        // every saved value while allowing only those source-defined clocks.
        for index in reopened.workspaceCatalog.classifierTypes.indices {
            if let original = before.workspaceCatalog.classifierTypes.first(where: { $0.id == reopened.workspaceCatalog.classifierTypes[index].id }) {
                reopened.workspaceCatalog.classifierTypes[index].updatedAtMilliseconds = original.updatedAtMilliseconds
            }
        }
        XCTAssertEqual(reopened, before)
    }

    private func storeMissingModelFailures(_ model: VaultClassifierViewModel) throws {
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].chatGPT.model = ""
        try coordinator.updateWorkspaceCatalog(catalog)
        model.refreshLocalState()
        for value in [item, unseen] {
            model.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", value.entryID)] =
                .init(platform: "youtube", item: value, code: .modelUnavailable)
        }
        XCTAssertTrue(model.persistFailedClassifications())
    }

    func testModelSelectionArmsOnlyAffectedMissingModelFailuresWithoutDispatch() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        let unrelated = VaultClassifierViewModel.inFlightKey("bilibili", "other")
        model.failedCloudClassifications[unrelated] = .init(platform: "bilibili", item: item, code: .modelUnavailable)
        for code in [NativeVideoTagsFailureCode.connectionIssue, .invalidResponse, .accessDenied, .limitReached,
                     .rateLimited, .signInRequired, .requestRejected, .serviceUnavailable, .taggingFailed] {
            var value = item
            value.entryID = "other-\(code.rawValue)"
            model.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", value.entryID)] =
                .init(platform: "youtube", item: value, code: code)
        }
        XCTAssertTrue(model.persistFailedClassifications())
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(model.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)]?.retryWhenSeen == true)
        for (failureKey, failure) in model.failedCloudClassifications where failureKey == unrelated || failure.code != .modelUnavailable {
            XCTAssertNil(failure.retryWhenSeen, failureKey)
            XCTAssertNil(failure.retryWithoutDispatch, failureKey)
        }
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(model.classificationCoalescer.pendingCount, 0)
        XCTAssertNil(model.classificationRecoveryTask)
        XCTAssertEqual(try pull(model).failureCode, .modelUnavailable, "Polling retains the visible error until a new appearance.")
        model.runPendingClassificationRecovery(now: .distantFuture)
        let callsBeforeAppearance = await engine.calls
        XCTAssertEqual(callsBeforeAppearance, 0)
        try await awaitDrain(model) { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertNotNil(model.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)])
    }

    func testModelSelectionEligibilitySurvivesRestartWithoutActivatingUnseenItems() async throws {
        let (first, _) = try makeModel(RecoveryFixtureEngine())
        try configureModelPicker(first)
        try storeMissingModelFailures(first)
        try first.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        await first.shutdown()
        let engine = RecoveryFixtureEngine()
        let (reopened, _) = try makeModel(engine)
        XCTAssertTrue(reopened.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(try pull(reopened).failureCode, .modelUnavailable)
        reopened.runPendingClassificationRecovery(now: .distantFuture)
        let initialCalls = await engine.calls
        XCTAssertEqual(initialCalls, 0)
        try await awaitDrain(reopened) { XCTAssertTrue(try pull(reopened, newAppearance: true).pending) }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(reopened.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)])
    }

    func testUnchangedOrRejectedModelSaveDoesNotRearmConsumedEligibility() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        var appeared = item
        appeared.newAppearance = true
        XCTAssertNil(model.heldFailure(platformID: "youtube", item: appeared))
        let saved = try XCTUnwrap(model.classificationFailureStore?.load(coordinator: XCTUnwrap(model.coordinator))[key])
        XCTAssertFalse(saved.retryWhenSeen ?? true)
        XCTAssertFalse(saved.retryWithoutDispatch ?? true)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        XCTAssertEqual(model.heldFailure(platformID: "youtube", item: appeared)?.code, .modelUnavailable)
        XCTAssertThrowsError(try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:unfetched", reasoningEffort: .low))
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWhenSeen ?? true)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .medium)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true, "A supported effort change is a meaningful repair for reasoningUnavailable too.")
    }

    func testModelSelectionRetrySchedulesLostAnswerWithoutDuplicateDispatch() async throws {
        let engine = RecoveryFixtureEngine(failure: ChatGPTClassificationFailure(underlying: URLError(.timedOut), dispatched: true))
        let (model, _) = try makeModel(engine)
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        try await awaitDrain(model) { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
        XCTAssertTrue(try pull(model, newAppearance: true).pending)
        XCTAssertEqual(model.pendingCloudClassifications.count, 1)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testAPIModelSelectionUsesSameBoundedMissingModelRecovery() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try storeMissingModelFailures(model)
        try configureAPIModelPicker(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "api:fixture-api:gpt-6-luna", reasoningEffort: .low)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertEqual(try pull(model).failureCode, .modelUnavailable)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
    }

    func testModelSelectionPreservesUndispatchedProofAndAlreadyArmedFailures() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        model.failedCloudClassifications[key]?.retryWithoutDispatch = true
        let unseenKey = VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)
        model.failedCloudClassifications[unseenKey]?.retryWhenSeen = true
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
        XCTAssertTrue(model.failedCloudClassifications[unseenKey]?.retryWhenSeen == true)
        XCTAssertNil(model.failedCloudClassifications[unseenKey]?.retryWithoutDispatch)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty, "Saving never activates saved pre-dispatch proof.")
    }

    func testModelSelectionRollsBackEligibilityIfFailureStoreCannotPersist() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        let blockedFile = directory.appendingPathComponent("blocked-failure-file")
        try FileManager.default.createDirectory(at: blockedFile, withIntermediateDirectories: true)
        model.classificationFailureStore = ClassificationFailureStore(fileURL: blockedFile)
        let originalCatalog = try XCTUnwrap(model.coordinator).snapshot().workspaceCatalog
        XCTAssertThrowsError(try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low))
        XCTAssertEqual(model.coordinator?.snapshot().workspaceCatalog, originalCatalog)
        XCTAssertNil(model.failedCloudClassifications[key]?.retryWhenSeen)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .modelUnavailable)
        XCTAssertNotNil(model.issue)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
    }

    func testAPIModelSelectionCanRetrySameChoiceAfterFailureStoreRepairAndRestart() async throws {
        let (first, _) = try makeModel(RecoveryFixtureEngine())
        try storeMissingModelFailures(first)
        try configureAPIModelPicker(first)
        let coordinator = try XCTUnwrap(first.coordinator)
        var missingAPIModel = coordinator.snapshot().workspaceCatalog
        missingAPIModel.classifierTypes[0].classificationProvider = .apiKey
        missingAPIModel.classifierTypes[0].apiKey = .init(profileID: "fixture-api", model: "")
        try coordinator.updateWorkspaceCatalog(missingAPIModel)
        first.refreshLocalState()
        LocalStateFile.flushAllPendingWrites()
        let before = coordinator.snapshot()
        let failureFile = directory.appendingPathComponent("classification-failures.json")
        let originalFailures = try Data(contentsOf: failureFile)
        try FileManager.default.removeItem(at: failureFile)
        try FileManager.default.createDirectory(at: failureFile, withIntermediateDirectories: true)
        XCTAssertThrowsError(try first.saveClassificationProvider(typeID: "recovery-type", providerModel: "api:fixture-api:gpt-6-luna", reasoningEffort: .low))
        XCTAssertEqual(coordinator.snapshot(), before, "A failure to arm must not commit the new selection.")
        XCTAssertNil(first.failedCloudClassifications[key]?.retryWhenSeen)
        await first.shutdown()
        try FileManager.default.removeItem(at: failureFile)
        try originalFailures.write(to: failureFile)
        let engine = RecoveryFixtureEngine()
        let (reopened, _) = try makeModel(engine)
        try assertStatePreservedAfterRestart(reopened, before: before)
        try configureAPIModelPicker(reopened)
        try reopened.saveClassificationProvider(typeID: "recovery-type", providerModel: "api:fixture-api:gpt-6-luna", reasoningEffort: .low)
        XCTAssertTrue(reopened.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertEqual(try pull(reopened).failureCode, .modelUnavailable)
        reopened.runPendingClassificationRecovery(now: .distantFuture)
        let callsBeforeAppearance = await engine.calls
        XCTAssertEqual(callsBeforeAppearance, 0)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        try await awaitDrain(reopened) { XCTAssertTrue(try pull(reopened, newAppearance: true).pending) }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(reopened.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)])
    }

    func testModelSelectionRestoresFailureEligibilityWhenCatalogAdmissionFails() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try storeMissingModelFailures(model)
        try configureAPIModelPicker(model)
        model.failedCloudClassifications[key]?.retryWithoutDispatch = true
        model.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)]?.retryWhenSeen = true
        var unrelated = item
        unrelated.entryID = "youtube:video:unrelated01"
        let unrelatedKey = VaultClassifierViewModel.inFlightKey("youtube", unrelated.entryID)
        model.failedCloudClassifications[unrelatedKey] = .init(platform: "youtube", item: unrelated, code: .connectionIssue)
        XCTAssertTrue(model.persistFailedClassifications())
        LocalStateFile.flushAllPendingWrites()
        let before = try XCTUnwrap(model.coordinator).snapshot()
        let stateFile = directory.appendingPathComponent("state.json")
        let healthyState = try Data(contentsOf: stateFile)
        let failureFile = directory.appendingPathComponent("classification-failures.json")
        let originalFailures = try Data(contentsOf: failureFile)
        let fault = Data("{".utf8)
        try fault.write(to: stateFile)
        XCTAssertThrowsError(try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "api:fixture-api:gpt-6-luna", reasoningEffort: .low))
        XCTAssertEqual(model.coordinator?.snapshot(), before)
        XCTAssertEqual(try Data(contentsOf: stateFile), fault)
        XCTAssertEqual(try Data(contentsOf: failureFile), originalFailures, "Rollback preserves all earlier eligibility, including unrelated failures.")
        XCTAssertNil(model.failedCloudClassifications[key]?.retryWhenSeen)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
        XCTAssertEqual(model.failedCloudClassifications[unrelatedKey]?.code, .connectionIssue)
        try healthyState.write(to: stateFile)
        await model.shutdown()
        let (reopened, _) = try makeModel(RecoveryFixtureEngine())
        try assertStatePreservedAfterRestart(reopened, before: before)
        XCTAssertEqual(try Data(contentsOf: failureFile), originalFailures)
        XCTAssertNil(reopened.failedCloudClassifications[key]?.retryWhenSeen)
    }

    func testModelSelectionDoesNotRewriteFailureStoreWithoutAffectedHolds() async throws {
        let (model, _) = try makeModel(RecoveryFixtureEngine())
        try configureModelPicker(model)
        let sentinel = directory.appendingPathComponent("unreadable-failure-state")
        let bytes = Data("future-or-malformed-state".utf8)
        try bytes.write(to: sentinel)
        model.classificationFailureStore = ClassificationFailureStore(fileURL: sentinel)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        XCTAssertTrue(model.failedCloudClassifications.isEmpty)
    }

    func testUndispatchedObservedItemRecoversOnSharedTimerWithoutNewAppearance() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, hub) = try makeModel(engine)
        try await awaitDrain(model) { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
        XCTAssertEqual(model.pendingCloudClassifications.count, 1)
        XCTAssertTrue(hub.items.last?.pending == true)
        XCTAssertNil(hub.items.last?.failureCode)
        XCTAssertNotNil(model.classificationRecoveryTask)
        XCTAssertNotNil(model.issue)
        let recovered = expectation(description: "Timer pushes the eventual tags")
        hub.onUpdate = { result in
            if !result.pending && result.tags.map(\.id) == ["games"] { recovered.fulfill() }
        }
        await engine.setFailure(nil)
        await fulfillment(of: [recovered], timeout: 4)
        let calls = await engine.calls
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertNil(model.classificationRecoveryTask)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertNil(model.issue)
        XCTAssertNil(model.classificationIssueOwner)
    }

    func testPredispatchRecoveryUsesCappedBackoffWithoutAttemptLimitOrPollingDuplicates() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, _) = try makeModel(engine)
        try await awaitDrain(model) { _ = try pull(model) }
        var expectedCalls = 1
        for delay in [2.0, 5, 10, 30, 60, 60, 60] {
            let pending = try XCTUnwrap(model.pendingCloudClassifications[key])
            let deadline = try XCTUnwrap(pending.nextAttemptAt)
            XCTAssertEqual(deadline.timeIntervalSinceNow, delay, accuracy: 0.75)
            for _ in 0..<8 { XCTAssertTrue(try pull(model).pending) }
            XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, deadline)
            XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
            XCTAssertEqual(model.classificationCoalescer.pendingCount, 0)
            let callsBefore = await engine.calls
            XCTAssertEqual(callsBefore, expectedCalls)
            try await awaitDrain(model) { model.runPendingClassificationRecovery(now: deadline) }
            expectedCalls += 1
        }
        let calls = await engine.calls
        XCTAssertEqual(calls, expectedCalls)
        XCTAssertEqual(model.pendingCloudClassifications[key]?.failures, 5)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
    }

    func testProviderRetryDateDelaysUndispatchedWork() async throws {
        let retryAt = Date().addingTimeInterval(120)
        let engine = RecoveryFixtureEngine(failure: neverDispatched(retryAt: retryAt))
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, retryAt)
        model.runPendingClassificationRecovery(now: retryAt.addingTimeInterval(-1))
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testMalformedAnswerStopsImmediatelyAndRetriesOnlyOnLaterAppearance() async throws {
        let engine = RecoveryFixtureEngine(failure: malformed())
        let (model, hub) = try makeModel(engine)
        try await awaitDrain(model) { _ = try pull(model, newAppearance: true) }
        var calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertNil(model.classificationRecoveryTask)
        XCTAssertEqual(hub.items.last?.failureCode, .invalidResponse)
        XCTAssertFalse(hub.items.last?.pending ?? true)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        for _ in 0..<8 { XCTAssertEqual(try pull(model).failureCode, .invalidResponse) }
        model.runPendingClassificationRecovery(now: .distantFuture)
        XCTAssertEqual(try pull(model).failureCode, .invalidResponse)
        calls = await engine.calls
        XCTAssertEqual(calls, 1, "Ordinary polling and connection recovery do not rearm malformed output.")
        try await awaitDrain(model) { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
        calls = await engine.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(model.failedCloudClassifications[key]?.code, .invalidResponse)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        await engine.setFailure(nil)
        XCTAssertEqual(try pull(model).failureCode, .invalidResponse)
        try await awaitDrain(model) { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
        calls = await engine.calls
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(hub.items.last?.tags.map(\.id), ["games"])
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
    }

    func testChangedMetadataDuringMalformedAttemptDoesNotCauseImmediateRetry() async throws {
        let entered = expectation(description: "First attempt started")
        let engine = RecoveryFixtureEngine(failure: malformed(), firstEntered: entered)
        let (model, _) = try makeModel(engine)
        let idle = expectation(description: "Malformed attempt settled")
        model.classificationCoalescer.onIdle = { idle.fulfill() }
        _ = try pull(model, newAppearance: true)
        await fulfillment(of: [entered], timeout: 3)
        var updated = item
        updated.title = "Games with more evidence"
        XCTAssertTrue(try pull(model, updated).pending)
        await engine.release()
        await fulfillment(of: [idle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.failedCloudClassifications[key]?.item.title, updated.title)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
    }

    func testOnlyCompletedMalformedAnswersGainReappearanceEligibility() async throws {
        let failures: [(any Error, Bool)] = [
            (CloudClassificationError.invalidOutput, true),
            (ChatGPTPlanError.invalidResponse, false),
            (ChatGPTPlanError.responseTooLarge, false),
            (ChatGPTPlanError.failedResponse, false),
            (ChatGPTProviderFailure(statusCode: 403), false),
            (ChatGPTProviderFailure(statusCode: 400), false),
            (ChatGPTProviderFailure(statusCode: 401), false)
        ]
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        for (error, expected) in failures {
            await engine.setFailure(ChatGPTClassificationFailure(underlying: error, dispatched: true))
            _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
            XCTAssertEqual(model.failedCloudClassifications[key]?.retryWhenSeen, expected)
            XCTAssertFalse(model.failedCloudClassifications[key]?.retryWithoutDispatch ?? true)
            XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        }
    }

    func testDispatchedFailuresBackOffWithoutAttemptCapAndRespectProviderWait() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        let errors: [any Error] = [ChatGPTPlanError.incompleteStream, URLError(.timedOut),
            URLError(.networkConnectionLost), ChatGPTPlanError.transientResponse,
            ChatGPTProviderFailure(statusCode: 408), ChatGPTProviderFailure(statusCode: 503)]
        for (index, error) in errors.enumerated() {
            await engine.setFailure(ChatGPTClassificationFailure(underlying: error, dispatched: true))
            try await awaitDrain(model) {
                if index == 0 { _ = try pull(model) }
                else { model.runPendingClassificationRecovery(now: .distantFuture) }
            }
            let deadline = try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt)
            XCTAssertEqual(deadline.timeIntervalSinceNow, [1.0, 2, 5, 10, 30, 30][index], accuracy: 0.75)
            for _ in 0..<5 { XCTAssertTrue(try pull(model, newAppearance: true).pending) }
            XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, deadline)
            let calls = await engine.calls
            XCTAssertEqual(calls, index + 1)
        }
        let until = Date().addingTimeInterval(180)
        await engine.setFailure(ChatGPTClassificationFailure(
            underlying: ChatGPTProviderFailure(statusCode: 429, retryAfter: until), dispatched: true))
        try await awaitDrain(model) { model.runPendingClassificationRecovery(now: .distantFuture) }
        XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, until)
        model.runPendingClassificationRecovery(now: until.addingTimeInterval(-1))
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
    }

    func testDirectRecoveryErrorWithoutDispatchProofIsNotAutomaticallyRetried() async throws {
        let engine = RecoveryFixtureEngine(failure: ChatGPTRecoveryPending(
            underlying: URLError(.notConnectedToInternet), retryAt: Date().addingTimeInterval(2)))
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWithoutDispatch ?? true)
    }

    func testUnwrappedInvalidOutputDoesNotInferChatGPTDispatchFromSelectedGroup() async throws {
        let engine = RecoveryFixtureEngine(failure: CloudClassificationError.invalidOutput)
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWhenSeen ?? true)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .invalidResponse)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testRestartKeepsUnseenFailuresInactiveAndOnlyObservingOneActivatesIt() async throws {
        let failedEngine = RecoveryFixtureEngine(failure: neverDispatched())
        let (first, _) = try makeModel(failedEngine)
        _ = await first.resolveClassificationChunk(platformID: "youtube", [item, unseen])
        XCTAssertEqual(first.pendingCloudClassifications.count, 2)
        await first.shutdown()
        let goodEngine = RecoveryFixtureEngine()
        let (reopened, _) = try makeModel(goodEngine)
        XCTAssertEqual(reopened.failedCloudClassifications.count, 2)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        XCTAssertNil(reopened.classificationRecoveryTask)
        reopened.runPendingClassificationRecovery(now: .distantFuture)
        let initialCalls = await goodEngine.calls
        XCTAssertEqual(initialCalls, 0)
        XCTAssertTrue(try pull(reopened, newAppearance: false).pending)
        XCTAssertEqual(reopened.pendingCloudClassifications.count, 1)
        let deadline = try XCTUnwrap(reopened.pendingCloudClassifications[key]?.nextAttemptAt)
        try await awaitDrain(reopened) { reopened.runPendingClassificationRecovery(now: deadline) }
        let calls = await goodEngine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNil(reopened.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        reopened.refreshStoragePublicationStatus()
        XCTAssertNil(reopened.failedCloudClassifications[key])
        XCTAssertNotNil(reopened.failedCloudClassifications[VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)])
    }

    func testMalformedEligibilitySurvivesRestartButMissingFlagsRemainConservative() async throws {
        let engine = RecoveryFixtureEngine(failure: malformed())
        let (first, _) = try makeModel(engine)
        _ = await first.resolveClassificationChunk(platformID: "youtube", [item])
        let oldKey = VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)
        first.failedCloudClassifications[oldKey] = .init(platform: "youtube", item: unseen, code: .invalidResponse)
        XCTAssertTrue(first.persistFailedClassifications())
        await first.shutdown()
        let goodEngine = RecoveryFixtureEngine()
        let (reopened, _) = try makeModel(goodEngine)
        XCTAssertTrue(reopened.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(try pull(reopened).failureCode, .invalidResponse)
        XCTAssertEqual(try pull(reopened, unseen, newAppearance: true).failureCode, .invalidResponse)
        try await awaitDrain(reopened) { XCTAssertTrue(try pull(reopened, newAppearance: true).pending) }
        let calls = await goodEngine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(reopened.failedCloudClassifications[oldKey])
    }

    func testValidEmptyTagsRemainSuccessfulAndDoNotArmAnyRetry() async throws {
        let engine = RecoveryFixtureEngine(empty: true)
        let (model, hub) = try makeModel(engine)
        try await awaitDrain(model) { _ = try pull(model, newAppearance: true) }
        XCTAssertTrue(hub.items.last?.tags.isEmpty == true)
        XCTAssertFalse(hub.items.last?.pending ?? true)
        XCTAssertNil(hub.items.last?.failureCode)
        XCTAssertTrue(model.failedCloudClassifications.isEmpty)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertFalse(try pull(model, newAppearance: true).pending)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.coordinator?.snapshot().workspaceCatalog.videoClassifications.count, 1)
    }

    func testAPIKeyMalformedAnswerKeepsItsExistingExplicitRetryBehavior() async throws {
        let engine = RecoveryFixtureEngine(failure: CloudClassificationError.invalidOutput)
        let (model, _) = try makeModel(engine)
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].classificationProvider = .apiKey
        catalog.classifierTypes[0].apiKey = .init(profileID: "fixture", model: "fixture")
        try coordinator.updateWorkspaceCatalog(catalog)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWhenSeen ?? true)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .invalidResponse)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testPendingWorkIsInvalidatedByDisabledPausedDeletedModelTaggingAndIdentityChanges() async throws {
        for change in ["disabled", "paused", "deleted", "model", "tagging", "identity", "kind"] {
            let engine = RecoveryFixtureEngine(failure: neverDispatched())
            let (model, _) = try makeModel(engine, location: directory.appendingPathComponent(change))
            _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
            XCTAssertNotNil(model.pendingCloudClassifications[key], change)
            let coordinator = try XCTUnwrap(model.coordinator)
            if change == "disabled" {
                var settings = coordinator.snapshot().settings
                settings.classificationEnabled = false
                try coordinator.updateSettings(settings)
            } else if change == "identity" {
                model.chatGPTStatus.accountID = "another-account"
            } else {
                var catalog = coordinator.snapshot().workspaceCatalog
                switch change {
                case "paused": catalog.classifierTypes[0].isPaused = true
                case "deleted": catalog.classifierTypes.removeAll()
                case "model": catalog.classifierTypes[0].chatGPT.model = "different-model"
                case "tagging": catalog.classifierTypes[0].tagging.houseRules = "Different instructions"
                case "kind": catalog.classifierTypes[0].enabledYouTubeEntryTypes = ["short"]
                default: XCTFail("Unknown fixture change")
                }
                try coordinator.updateWorkspaceCatalog(catalog)
            }
            model.refreshLocalState()
            XCTAssertTrue(model.pendingCloudClassifications.isEmpty, change)
            XCTAssertNil(model.classificationRecoveryTask, change)
            await engine.setFailure(nil)
            model.runPendingClassificationRecovery(now: .distantFuture)
            let calls = await engine.calls
            XCTAssertEqual(calls, 1, change)
        }
    }

    func testGroupChangeBeforeCoalescerDispatchDoesNotRunOldObservation() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try await awaitDrain(model) {
            _ = try pull(model)
            let coordinator = try XCTUnwrap(model.coordinator)
            var catalog = coordinator.snapshot().workspaceCatalog
            catalog.classifierTypes[0].chatGPT.model = "different-model"
            try coordinator.updateWorkspaceCatalog(catalog)
            model.refreshLocalState()
        }
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        XCTAssertTrue(model.queuedClassificationContexts.isEmpty)
    }

    func testObservationAfterGroupChangeRunsUnderNewSettingsOnceOldQueueSettles() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, hub) = try makeModel(engine)
        try await awaitDrain(model) {
            _ = try pull(model)
            let coordinator = try XCTUnwrap(model.coordinator)
            var catalog = coordinator.snapshot().workspaceCatalog
            catalog.classifierTypes[0].chatGPT.model = "different-model"
            try coordinator.updateWorkspaceCatalog(catalog)
            model.refreshLocalState()
            _ = try pull(model, newAppearance: true)
        }
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(hub.items.last?.tags.map(\.id), ["games"])
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        XCTAssertTrue(model.latestCloudClassificationContexts.isEmpty)
    }

    func testHumanCorrectionWhileWaitingResolvesWithoutAnotherDispatch() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, hub) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        let deadline = try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt)
        _ = try model.coordinator?.submitCorrection(classifierTypeID: "recovery-type", platformID: "youtube",
            entryID: item.entryID, correctTagIDs: ["games"])
        model.runPendingClassificationRecovery(now: deadline)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(hub.items.last?.tags.map(\.id), ["games"])
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertNil(model.classificationRecoveryTask)
    }

    func testHumanCorrectionClearsConservativeHistoricalFailureBeforeServingCachedTags() async throws {
        let engine = RecoveryFixtureEngine(failure: malformed())
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertTrue(model.reserveClassificationRetries([key: item]))
        _ = try model.coordinator?.submitCorrection(classifierTypeID: "recovery-type", platformID: "youtube",
            entryID: item.entryID, correctTagIDs: ["games"])
        let response = try pull(model)
        XCTAssertEqual(response.tags.map(\.id), ["games"])
        XCTAssertNil(response.failureCode)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testRecoveryPreservesAnUnrelatedSettingsBanner() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        model.issue = "Settings could not be saved."
        await engine.setFailure(nil)
        let deadline = try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt)
        try await awaitDrain(model) { model.runPendingClassificationRecovery(now: deadline) }
        XCTAssertEqual(model.issue, "Settings could not be saved.")
        XCTAssertNil(model.classificationIssueOwner)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
    }

    func testRecoveryPreservesAnotherItemsNewerFailureBanner() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        _ = await model.resolveClassificationChunk(platformID: "youtube", [unseen])
        let message = model.issue
        let unseenKey = VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)
        XCTAssertEqual(model.classificationIssueOwner?.key, unseenKey)
        await engine.setFailure(nil)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertEqual(model.issue, message)
        XCTAssertEqual(model.classificationIssueOwner?.key, unseenKey)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [unseen])
        XCTAssertNil(model.issue)
        XCTAssertNil(model.classificationIssueOwner)
    }

    func testShutdownCancelsPendingTimerAndKeepsOnlyDurableEligibility() async throws {
        let engine = RecoveryFixtureEngine(failure: neverDispatched())
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        XCTAssertNotNil(model.classificationRecoveryTask)
        await model.shutdown()
        XCTAssertNil(model.classificationRecoveryTask)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
        model.runPendingClassificationRecovery(now: .distantFuture)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1)
    }

    func testRecoveryWakeOnlyReschedulesObservedPendingItemsWithoutDispatchingSavedBacklog() async throws {
        let retryAt = Date().addingTimeInterval(3_600)
        let engine = RecoveryFixtureEngine(failure: neverDispatched(retryAt: retryAt))
        let (model, _) = try makeModel(engine)
        _ = await model.resolveClassificationChunk(platformID: "youtube", [item])
        let unseenKey = VaultClassifierViewModel.inFlightKey("youtube", unseen.entryID)
        model.failedCloudClassifications[unseenKey] = .init(platform: "youtube", item: unseen,
            code: .connectionIssue, retryWithoutDispatch: true)
        XCTAssertTrue(model.persistFailedClassifications())
        XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, retryAt)
        await engine.setFailure(nil)
        try await awaitDrain(model) {
            model.wakePendingClassificationRecovery()
            XCTAssertEqual(model.pendingCloudClassifications.count, 1)
            XCTAssertLessThanOrEqual(try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt), Date())
            XCTAssertTrue(model.inFlightVideoClassifications.isEmpty, "Wake only schedules the shared timer.")
            XCTAssertEqual(model.classificationCoalescer.pendingCount, 0)
        }
        let calls = await engine.calls
        XCTAssertEqual(calls, 2)
        XCTAssertNil(model.coordinator?.flushPendingPublication(), "Result must be durable before retiring its saved reservation")
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertNotNil(model.failedCloudClassifications[unseenKey])
        XCTAssertNil(model.pendingCloudClassifications[unseenKey])
    }

    func testTypedProviderDiagnosticsMapWithoutConflatingRateAndUsageLimits() {
        let cases: [(ChatGPTProviderFailure, NativeVideoTagsFailureCode)] = [
            (.init(statusCode: 429), .rateLimited),
            (.init(statusCode: 429, code: "subscription_sharing_usage_limit_exceeded"), .limitReached),
            (.init(statusCode: 401), .signInRequired),
            (.init(statusCode: 403), .accessDenied),
            (.init(statusCode: 400), .requestRejected),
            (.init(statusCode: 503), .serviceUnavailable)
        ]
        for (failure, expected) in cases {
            let wrapped = ChatGPTClassificationFailure(underlying: failure, dispatched: false)
            XCTAssertEqual(VaultClassifierViewModel.taggingFailureCode(wrapped), expected)
        }
    }
    func testReviewDiscardDoesNotArmOldModelAgain() async throws {
        #if !os(macOS)
        throw XCTSkip("Uses the macOS immutable-file attribute to fail only main-state publication")
        #else
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        let coordinator = try XCTUnwrap(model.coordinator)
        var baseline = coordinator.snapshot().workspaceCatalog
        baseline.classifierTypes[0].chatGPT.model = "retired-model"
        try coordinator.updateWorkspaceCatalog(baseline)
        model.refreshLocalState()
        XCTAssertNil(coordinator.flushPendingPublication())
        let main = directory.appendingPathComponent("state.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: main.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: main.path) }
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        let failed = try XCTUnwrap(coordinator.flushPendingPublication())
        XCTAssertEqual(failed.phase, .unsaved)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: main.path)
        let discarded = await model.discardStoragePublication(generation: failed.generation)
        XCTAssertTrue(discarded)
        XCTAssertEqual(coordinator.snapshot().workspaceCatalog.classifierTypes[0].chatGPT.model, "retired-model")
        // A discarded repair must leave the original unavailable model held.
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .modelUnavailable)
        try await Task.sleep(nanoseconds: 200_000_000)
        let calls = await engine.calls
        XCTAssertEqual(calls, 0, "Discard must not release another request against the discarded old model")
        let (reopened, _) = try makeModel(engine)
        XCTAssertEqual(try pull(reopened, newAppearance: true).failureCode, .modelUnavailable)
        XCTAssertEqual(try pull(reopened, unseen, newAppearance: true).failureCode, .modelUnavailable)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        await reopened.resumeChatGPTClassificationsForVisibleEntries()
        XCTAssertNil(reopened.failedCloudClassifications[key]?.retryModelRepair)
        XCTAssertTrue(reopened.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty, "Explicit Retry still arms without queue replay")
        let callsAfterRetry = await engine.calls
        XCTAssertEqual(callsAfterRetry, 0)
        #endif
    }

    func testNewModelRepairRebindsButUnchangedSelectionDoesNotReviveConsumedReservation() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        let first = try XCTUnwrap(model.failedCloudClassifications[key]?.retryModelRepair)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .high)
        let next = try XCTUnwrap(model.failedCloudClassifications[key]?.retryModelRepair)
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(next.modelVersion, model.coordinator?.snapshot().workspaceCatalog.classifierTypes[0].cloudModelVersion)
        XCTAssertTrue(model.reserveClassificationRetries([key: item]))
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .high)
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWhenSeen ?? true)
        XCTAssertFalse(model.failedCloudClassifications[key]?.retryWithoutDispatch ?? true)
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
    }

    func testModelRepairEligibilityDoesNotApplyToDifferentGroupWithSameModelVersion() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try configureModelPicker(model)
        try storeMissingModelFailures(model)
        try model.saveClassificationProvider(typeID: "recovery-type", providerModel: "chatgpt:gpt-6-luna", reasoningEffort: .low)
        let coordinator = try XCTUnwrap(model.coordinator)
        var replacement = coordinator.snapshot().workspaceCatalog
        replacement.classifierTypes[0].id = "replacement-group"
        try coordinator.updateWorkspaceCatalog(replacement)
        model.refreshLocalState()
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .modelUnavailable)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(model.classificationCoalescer.pendingCount, 0)
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
    }

}

extension ClassificationRecoveryTests {
    func testAPIImageRetryAfterSwitchingToTextOnly() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        try configureAPIModelPicker(model)
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        catalog.classifierTypes[0].classificationProvider = .apiKey
        catalog.classifierTypes[0].apiKey = .init(profileID: "fixture-api", model: "gpt-6-luna")
        catalog.classifierTypes[0].tagging.postImages = false
        try coordinator.updateWorkspaceCatalog(catalog)
        model.refreshLocalState()
        var caption = NativeVideoTagsBatchItem(entryID: "youtube:post:caption", creatorID: item.creatorID,
            title: "A real caption", entryType: "post")
        let key = VaultClassifierViewModel.inFlightKey("youtube", caption.entryID)
        model.failedCloudClassifications[key] = .init(platform: "youtube", item: caption, code: .invalidResponse,
            savedImageCount: 1)
        await model.retryFailedClassifications(profileID: "fixture-api")
        XCTAssertFalse(model.inFlightVideoClassifications.contains(key))
        XCTAssertNotNil(model.heldFailure(platformID: "youtube", item: caption))
        caption.newAppearance = true
        XCTAssertNil(model.heldFailure(platformID: "youtube", item: caption))
        XCTAssertEqual(model.failedCloudClassifications[key]?.requiredImageCount, 0)
    }

    func testTaggingPrivacyOnLiveBridgeShape() async throws {
        let engine = RecoveryFixtureEngine()
        let (model, _) = try makeModel(engine)
        let coordinator = try XCTUnwrap(model.coordinator)
        var catalog = coordinator.snapshot().workspaceCatalog
        let index = try XCTUnwrap(catalog.classifierTypes.firstIndex { $0.id == "recovery-type" })
        catalog.classifierTypes[index].chatGPT.model = "gpt-6.1-sol"
        catalog.classifierTypes[index].tagging.postImages = true
        catalog.classifierTypes[index].tagging.postWordLimit = 3
        try coordinator.updateWorkspaceCatalog(catalog)
        let reply = model.handleSharedHubRequest(.init(sourcePeerID:"fixture", requestID:"info",
            operation:.collectionInfo, bodyData: Data("{}".utf8)))
        let info = try JSONDecoder().decode(NativeCollectionInfoResponse.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(reply.body)))
        let policy = try XCTUnwrap(info.evidencePolicies?["youtube"])
        XCTAssertTrue(policy.postImages)
        XCTAssertFalse(policy.videoThumbnails)
        XCTAssertFalse(policy.otherImages)
        XCTAssertEqual(policy.postWordLimit, 3)
        let jpeg = Data([255,216,255] + Array(repeating: UInt8(77), count: 256) + [255,217])
        var post = NativeVideoTagsBatchItem(entryID:"youtube:post:post01", creatorID:item.creatorID,
            title:"One two three four five", entryType:"post", imageJPEGs:[jpeg,jpeg])
        let prepared = try XCTUnwrap(post.authorizedEvidence(platform:"youtube", policy:policy))
        XCTAssertEqual(prepared.title,"One two three")
        XCTAssertEqual(prepared.classificationInput.imageJPEGs.count,2)
        XCTAssertNil(post.authorizedEvidence(platform:"youtube",policy:nil)?.imageJPEGs)
        XCTAssertFalse(prepared.improves(on: prepared))
        let batch = NativeVideoTagsBatchRequest(platformID:"youtube",items:[post])
        try batch.validate()
        try await awaitDrain(model) {
            let response = model.handleSharedHubRequest(.init(sourcePeerID:"fixture",requestID:"batch",
                operation:.videoTagsBatch,bodyData:try JSONEncoder().encode(batch)))
            XCTAssertNil(response.error)
        }
        let submitted = await engine.observed
        XCTAssertEqual(submitted.last?.imageJPEGs.count,2)
        XCTAssertTrue(submitted.last?.dynamicSuffix.contains("One two three") == true)
        XCTAssertFalse(submitted.last?.dynamicSuffix.contains("four five") == true)
        post.entryID = "youtube:post:private"
        post.title = "[Image-only post]"
        post.imageOnly = true
        XCTAssertNil(post.authorizedEvidence(platform:"youtube",policy:nil))
        let store = ClassificationFailureStore(fileURL: directory.appendingPathComponent("probe-failure.json"))
        try store.save(["probe":.init(platform:"youtube",item:post,code:.serviceUnavailable)])
        let stored = try XCTUnwrap(store.load(coordinator:coordinator).values.first)
        XCTAssertNil(stored.item.imageJPEGs)
        XCTAssertEqual(stored.item.imageOnly, true)
        XCTAssertEqual(stored.requiredImageCount, 2)
        var richer = prepared
        richer.imageJPEGs = [jpeg, jpeg, jpeg, jpeg]
        try store.save(["upgrade": .init(platform: "youtube", item: richer, code: .accessDenied)])
        let upgrade = try XCTUnwrap(store.load(coordinator: coordinator).values.first)
        XCTAssertEqual(upgrade.requiredImageCount, 4)
        XCTAssertNil(upgrade.item.imageJPEGs)
        let upgradeKey = VaultClassifierViewModel.inFlightKey("youtube", richer.entryID)
        model.failedCloudClassifications[upgradeKey] = upgrade
        XCTAssertFalse(model.retireDurablyResolvedFailure(platformID: "youtube", entryID: richer.entryID))
        model.failedCloudClassifications.removeValue(forKey: upgradeKey)
        let key = VaultClassifierViewModel.inFlightKey("youtube", post.entryID)
        model.failedCloudClassifications[key] = stored
        await model.retryFailedClassifications()
        XCTAssertEqual(model.failedCloudClassifications[key]?.retryWhenSeen, true)
        XCTAssertFalse(model.inFlightVideoClassifications.contains(key))
        var less = prepared
        less.imageJPEGs = [jpeg]
        XCTAssertTrue(prepared.improves(on: less))
        XCTAssertFalse(less.improves(on: prepared))
        var lookup = stored.item
        lookup.entryID = prepared.entryID
        let savedLookup = NativeVideoTagsBatchRequest(platformID: "youtube", items: [lookup])
        try savedLookup.validate()
        let response = model.handleSharedHubRequest(.init(sourcePeerID: "fixture", requestID: "saved",
            operation: .videoTagsBatch, bodyData: try JSONEncoder().encode(savedLookup)))
        let saved = try JSONDecoder().decode(NativeVideoTagsBatchResponse.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(response.body)))
        XCTAssertFalse(try XCTUnwrap(saved.items.first).skipped)
        XCTAssertFalse(try XCTUnwrap(saved.items.first).pending)
        var bad = post
        bad.imageJPEGs = [Data(repeating:0,count:42_001)]
        XCTAssertThrowsError(try NativeVideoTagsBatchRequest(platformID:"youtube",items:[bad]).validate())
        bad.imageJPEGs = Array(repeating:jpeg,count:21)
        XCTAssertThrowsError(try NativeVideoTagsBatchRequest(platformID:"youtube",items:[bad]).validate())
        catalog.classifierTypes[index].tagging.postImages = false
        try coordinator.updateWorkspaceCatalog(catalog)
        let single = NativeVideoTagsRequest(platformID:"youtube",entryID:post.entryID,creatorID:post.creatorID,
            title:post.title,entryType:"post",imageJPEGs:[jpeg],imageOnly:true)
        let blocked = model.handleSharedHubRequest(.init(sourcePeerID:"fixture",requestID:"revoked",
            operation:.videoTags,bodyData:try JSONEncoder().encode(single)))
        let result = try JSONDecoder().decode(NativeVideoTagsResponse.self,
            from:JSONSerialization.data(withJSONObject:XCTUnwrap(blocked.body)))
        XCTAssertTrue(result.skipped)
        XCTAssertFalse(result.pending)
    }
}
