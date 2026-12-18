import Foundation
import XCTest
import VaultClassifierCore
import VaultClassifierBridge
@testable import VaultClassifierResearch
@testable import VaultClassifierApp
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private actor ReservationResponseGate {
    private(set) var started = 0
    private var open = false
    func begin() -> Int { started += 1; return started }
    func releaseAll() { open = true }
    func wait() async throws {
        while !open { try await Task.sleep(nanoseconds: 5_000_000) }
        try Task.checkCancellation()
    }
}

private actor ReservationEngineEntries {
    private(set) var count = 0
    func enter() { count += 1 }
}

private struct ReservationTrackedEngine: BatchClassificationEngine {
    let base: any ClassificationEngine
    let entries: ReservationEngineEntries
    var modelVersion: String { base.modelVersion }
    func classify(_ request: LLMClassificationRequest) async throws -> LLMClassificationResult {
        await entries.enter()
        return try await base.classify(request)
    }
    func classifyBatch(_ requests: [LLMClassificationRequest]) async throws -> [LLMClassificationResult] {
        await entries.enter()
        return try await base.classifyAll(requests)
    }
}

private struct ReservationTrackedResolver: CloudClassificationEngineResolving {
    let client: ChatGPTAccountClient
    let entries: ReservationEngineEntries
    func resolveCloudEngine(for type: ClassifierTypeAsset) async throws -> any ClassificationEngine {
        ReservationTrackedEngine(base: try await client.resolveCloudEngine(for: type), entries: entries)
    }
}

/// The account client, admission queue, engine and persistence are real. Only
/// HTTP is replaced by a cancellation-aware gate and synthetic SSE replies.
@MainActor
final class ClassificationRecoveryReservationTests: XCTestCase {
    private enum FixtureError: Error { case waitExpired }
    private var directory: URL!
    private var models: [VaultClassifierViewModel] = []
    private var clients: [ChatGPTAccountClient] = []
    private let item = NativeVideoTagsBatchItem(entryID: "youtube:video:reserve0001",
        creatorID: "youtube:handle:@fixture", title: "Games reservation")
    private let second = NativeVideoTagsBatchItem(entryID: "youtube:video:reserve0002",
        creatorID: "youtube:handle:@fixture", title: "Games second")
    private var key: String { VaultClassifierViewModel.inFlightKey("youtube", item.entryID) }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vault-recovery-reservation-\(UUID().uuidString)")
    }
    override func tearDown() async throws {
        for model in models { await model.shutdown() }
        for client in clients { await client.shutdown() }
        models.removeAll(); clients.removeAll()
        LocalStateFile.flushAllPendingWrites()
        try? FileManager.default.removeItem(at: directory)
    }

    private func writeSyntheticCredential(at root: URL, expired: Bool = false) throws {
        try VaultPrivateFile.createDirectory(at: root)
        let credential: [String: Any] = ["schemaVersion": 1, "clientID": "oaiapp_reservation_fixture",
            "subject": "reservation-subject", "email": "reservation@example.invalid",
            "accessToken": "fixture-access", "refreshToken": "fixture-refresh", "idToken": "fixture-id",
            "scopes": [ChatGPTPlanProtocol.requiredPlanScope],
            "expiresAt": Date().addingTimeInterval(expired ? -10 : 3_600).timeIntervalSinceReferenceDate]
        var data = try JSONSerialization.data(withJSONObject: credential)
        #if os(Windows)
        data = try VaultPrivateFile.protectedData(data)
        #endif
        try data.write(to: root.appendingPathComponent("account.json"))
        try VaultPrivateFile.restrict(root.appendingPathComponent("account.json"))
    }

    private func completed(_ text: String) throws -> Data {
        let event: [String: Any] = ["type": "response.completed", "response": ["status": "completed",
            "output": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]]]
        return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event)) + Data("\n\n".utf8)
    }

    private func makeClient(at root: URL, gate: ReservationResponseGate, limited: Bool,
                            malformedFirst: Bool = false, renewal: ReservationResponseGate? = nil, denyFirst: Bool = false,
                            waitAfterDenial: TimeInterval? = nil, brokenStream: Bool = false) throws -> ChatGPTAccountClient {
        let accountRoot = root.appendingPathComponent("account")
        if !FileManager.default.fileExists(atPath: accountRoot.appendingPathComponent("account.json").path) {
            try writeSyntheticCredential(at: accountRoot, expired: renewal != nil)
        }
        if limited {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            var data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "day": formatter.string(from: Date()), "requests": 1])
            #if os(Windows)
            data = try VaultPrivateFile.protectedData(data)
            #endif
            try data.write(to: accountRoot.appendingPathComponent("usage.json"))
        }
        let valid = try completed(#"{"items":[{"index":0,"tags":[{"name":"Games","confidence":5}]}]}"#)
        let malformed = try completed("not valid classification JSON")
        let client = try ChatGPTAccountClient(directory: accountRoot, dailyRequestLimit: limited ? 1 : nil,
            maximumConcurrentClassifications: 1, http: .init { request, consume in
                if let renewal, request.url == ChatGPTPlanProtocol.tokenEndpoint {
                    if await renewal.begin() == 1 { throw ChatGPTProviderFailure(statusCode: 403) }
                    try consume(Data(#"{"access_token":"renewed","refresh_token":"rotated","token_type":"bearer","expires_in":3600}"#.utf8))
                    return
                }
                XCTAssertEqual(request.url?.host, "api.openai.com")
                let ordinal = await gate.begin()
                if brokenStream {
                    try consume(Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"part\"}\n\n".utf8))
                    try consume(Data("data: {broken}\n\n".utf8))
                    return
                }
                if denyFirst && ordinal == 1 {
                    throw ChatGPTProviderFailure(statusCode: 403, retryAfter: waitAfterDenial.map { Date().addingTimeInterval($0) })
                }
                if malformedFirst && ordinal == 1 { try consume(malformed); return }
                try await gate.wait()
                try consume(valid)
            })
        clients.append(client)
        return client
    }

    private func makeModel(gate: ReservationResponseGate, limited: Bool = true,
                           malformedFirst: Bool = false, location: URL? = nil,
                           renewal: ReservationResponseGate? = nil, denyFirst: Bool = false,
                           waitAfterDenial: TimeInterval? = nil, brokenStream: Bool = false) async throws
        -> (VaultClassifierViewModel, ChatGPTAccountClient, ReservationEngineEntries) {
        let root = location ?? directory!
        let client = try makeClient(at: root, gate: gate, limited: limited, malformedFirst: malformedFirst, renewal: renewal,
                                    denyFirst: denyFirst, waitAfterDenial: waitAfterDenial, brokenStream: brokenStream)
        let model = try VaultClassifierViewModel(headlessVaultDirectory: root)
        models.append(model)
        let status = await client.status()
        let coordinator = try XCTUnwrap(model.coordinator)
        if !coordinator.hasClassifierTypes(platformID: "youtube") {
            var catalog = WorkspaceCatalog.starter()
            let tree = TagTreeAsset(id: "reservation-tree", name: "Topics", nodes: [.init(id: "games", name: "Games")])
            catalog.trees.append(tree)
            let dataset = try XCTUnwrap(catalog.datasets.first)
            catalog.classifierTypes.append(.init(id: "reservation-type", name: "YouTube", treeID: tree.id,
                treeRevision: tree.revision, datasetID: dataset.id, datasetRevision: dataset.revision,
                applicablePlatformIDs: ["youtube"], chatGPT: .init(accountID: status.accountID, model: "fixture")))
            try coordinator.updateWorkspaceCatalog(catalog)
            for item in [item, second] {
                try coordinator.collectPlatformEntry(.init(platform: "youtube", entryID: item.entryID,
                    sourceID: item.creatorID, surface: .feed, evidence: .init(title: item.title)))
            }
        }
        let entries = ReservationEngineEntries()
        model.chatGPTClient = client
        model.chatGPTStatus = status
        coordinator.setCloudEngineResolver(ReservationTrackedResolver(client: client, entries: entries))
        model.refreshLocalState()
        return (model, client, entries)
    }

    private func pull(_ model: VaultClassifierViewModel, newAppearance: Bool = false) throws -> NativeVideoTagsResponse {
        let request = NativeVideoTagsRequest(platformID: "youtube", entryID: item.entryID,
            creatorID: item.creatorID, title: item.title, newAppearance: newAppearance)
        let reply = model.handleSharedHubRequest(.init(sourcePeerID: "fixture-browser", requestID: UUID().uuidString,
            operation: .videoTags, bodyData: try JSONEncoder().encode(request)))
        XCTAssertNil(reply.error)
        return try JSONDecoder().decode(NativeVideoTagsResponse.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(reply.body)))
    }

    private func eventually(_ condition: @escaping () async -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Gated account request did not reach the expected state", file: file, line: line)
        throw FixtureError.waitExpired
    }

    private func observeLimitedItem(_ model: VaultClassifierViewModel) async throws {
        let idle = expectation(description: "Local cap leaves item waiting")
        model.classificationCoalescer.onIdle = { idle.fulfill() }
        XCTAssertTrue(try pull(model).pending)
        await fulfillment(of: [idle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
        XCTAssertNotNil(model.pendingCloudClassifications[key]?.nextAttemptAt)
    }

    private func assertConservativeReservation(_ model: VaultClassifierViewModel,
                                               code: NativeVideoTagsFailureCode = .limitReached,
                                               file: StaticString = #filePath, line: UInt = #line) throws {
        let saved = try XCTUnwrap(model.classificationFailureStore?.load(coordinator: XCTUnwrap(model.coordinator))[key],
                                  file: file, line: line)
        XCTAssertEqual(saved.code, code, file: file, line: line)
        XCTAssertEqual(saved.retryWithoutDispatch, false, file: file, line: line)
        XCTAssertEqual(saved.retryWhenSeen, false, file: file, line: line)
    }

    func testBrokenPartialStreamCannotReplayOnReappearance() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate, limited: false, brokenStream: true)
        XCTAssertTrue(try pull(model).pending)
        try await eventually { model.failedCloudClassifications[self.key] != nil
            && !model.inFlightVideoClassifications.contains(self.key) }
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .invalidResponse)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        let status = await client.status(), started = await gate.started
        XCTAssertEqual(started, 1)
        XCTAssertEqual(status.requestsToday, 1)
        try assertConservativeReservation(model, code: .invalidResponse)
    }

    func testExplicitRepairDuringServerWaitDoesNotNeedASecondRetry() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate, limited: false, denyFirst: true, waitAfterDenial: 2.3)
        XCTAssertTrue(try pull(model).pending)
        try await eventually { model.failedCloudClassifications[self.key]?.deniedBeforeInference == true
            && !model.inFlightVideoClassifications.contains(self.key) }
        let held = await client.status()
        let deadline = try XCTUnwrap(held.recoveryAt)
        await model.resumeChatGPTClassificationsForVisibleEntries()
        XCTAssertTrue(try pull(model).pending)
        try await eventually { !model.inFlightVideoClassifications.contains(self.key) }
        let scheduled = try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt)
        XCTAssertGreaterThanOrEqual(scheduled, deadline)
        let before = await gate.started
        XCTAssertEqual(before, 1)
        try await eventually { await gate.started == 2 }
        XCTAssertGreaterThanOrEqual(Date(), deadline)
        await gate.releaseAll()
        try await eventually { !model.inFlightVideoClassifications.contains(self.key) }
        XCTAssertEqual(try pull(model).tags.map(\.id), ["games"])
        let status = await client.status()
        XCTAssertEqual(status.requestsToday, 1)
        XCTAssertFalse(status.needsRetry)
    }

    func testAdmissionDenialRemainsHeldOnRestartWithoutExplicitRepair() async throws {
        let firstGate = ReservationResponseGate()
        let (first, original, _) = try await makeModel(gate: firstGate, limited: false, denyFirst: true)
        XCTAssertTrue(try pull(first).pending)
        try await eventually { first.failedCloudClassifications[self.key]?.deniedBeforeInference == true
            && !first.inFlightVideoClassifications.contains(self.key) }
        await first.shutdown()
        await original.shutdown()
        let gate = ReservationResponseGate()
        let (reopened, client, _) = try await makeModel(gate: gate, limited: false)
        let status = await client.status()
        XCTAssertEqual(status.requestsToday, 0)
        XCTAssertTrue(status.needsRetry)
        XCTAssertEqual(try pull(reopened, newAppearance: true).failureCode, .accessDenied)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
        let count = await gate.started
        XCTAssertEqual(count, 0)
        await reopened.resumeChatGPTClassificationsForVisibleEntries()
        XCTAssertTrue(try pull(reopened).pending)
        try await eventually { await gate.started == 1 }
        try assertConservativeReservation(reopened, code: .accessDenied)
        await gate.releaseAll()
        try await eventually { !reopened.inFlightVideoClassifications.contains(self.key) }
        XCTAssertEqual(try pull(reopened).tags.map(\.id), ["games"])
    }

    func testAdmissionDenialWaitsForRepairThenOnlyObservedCardRetriesOnce() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate, limited: false, denyFirst: true)
        let hub = RecoveryFixtureHub()
        model.sharedHubClient = hub
        XCTAssertTrue(try pull(model, newAppearance: true).pending)
        try await eventually { hub.items.last?.failureCode == .accessDenied }
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.failedCloudClassifications[key]?.deniedBeforeInference == true)
        let held = await client.status()
        XCTAssertTrue(held.needsRetry)
        XCTAssertEqual(held.requestsToday, 0)
        // Fresh input, a browser refresh, and the recovery timer cannot probe a blocked account.
        model.queueVideoClassification(platformID: "youtube", items: [second])
        let other = VaultClassifierViewModel.inFlightKey("youtube", second.entryID)
        try await eventually { model.failedCloudClassifications[other] != nil }
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        model.runPendingClassificationRecovery(now: .distantFuture)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .accessDenied)
        let firstCount = await gate.started
        XCTAssertEqual(firstCount, 1)
        await model.resumeChatGPTClassificationsForVisibleEntries()
        let afterRepair = await gate.started
        XCTAssertEqual(afterRepair, 1)
        XCTAssertTrue(try pull(model).pending)
        XCTAssertTrue(try pull(model, newAppearance: true).pending)
        try await eventually { await gate.started == 2 }
        try assertConservativeReservation(model, code: .accessDenied)
        let saved = try XCTUnwrap(model.classificationFailureStore?.load(coordinator: XCTUnwrap(model.coordinator)))
        XCTAssertNil(saved[key]?.deniedBeforeInference)
        XCTAssertTrue(saved[other]?.deniedBeforeInference == true)
        await gate.releaseAll()
        try await eventually { hub.items.last?.tags.map(\.id) == ["games"] }
        XCTAssertNil(model.coordinator?.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertEqual(try pull(model).tags.map(\.id), ["games"])
        let final = await client.status(), count = await gate.started
        XCTAssertEqual(final.requestsToday, 1)
        XCTAssertEqual(count, 2)
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertNotNil(model.failedCloudClassifications[other])
    }

    func testDeniedRenewalRecoversVisibleCardOnTimerWithoutManualActions() async throws {
        let gate = ReservationResponseGate(), renewal = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate, limited: false, renewal: renewal)
        let hub = RecoveryFixtureHub()
        model.sharedHubClient = hub
        XCTAssertTrue(try pull(model, newAppearance: true).pending)
        try await eventually { model.pendingCloudClassifications[self.key]?.nextAttemptAt != nil
            && !model.inFlightVideoClassifications.contains(self.key) }
        XCTAssertEqual(hub.items.last?.failureCode, .accessDenied)
        let held = await client.status()
        XCTAssertFalse(held.needsRetry)
        XCTAssertNotNil(held.recoveryAt)
        XCTAssertEqual(held.requestsToday, 0)
        XCTAssertEqual(try pull(model).failureCode, .accessDenied)
        // No Retry, model refresh, clock override, second appearance or forced wake.
        try await eventually { await gate.started == 1 }
        let attempts = await renewal.started
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(hub.items.last?.pending == true)
        try assertConservativeReservation(model, code: .accessDenied)
        await gate.releaseAll()
        try await eventually { hub.items.last?.tags.map(\.id) == ["games"] }
        // The saved reservation retires only once the new tags are durable.
        XCTAssertNil(model.coordinator?.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        let final = await client.status()
        XCTAssertEqual(final.requestsToday, 1)
        XCTAssertNil(final.recoveryAt)
        XCTAssertNil(final.issue)
    }

    func testDailyLimitStaysVisibleUntilAutomaticRetryStarts() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate)
        let hub = RecoveryFixtureHub()
        model.sharedHubClient = hub
        try await observeLimitedItem(model)
        let waiting = NativeVideoTagsBatchResponseItem(entryID: item.entryID, tags: [], failureCode: .limitReached)
        XCTAssertEqual(hub.items.last, waiting)

        let deadline = try XCTUnwrap(model.pendingCloudClassifications[key]?.nextAttemptAt)
        let single = try pull(model, newAppearance: true)
        XCTAssertEqual(single.failureCode, .limitReached)
        XCTAssertFalse(single.pending)
        let batch = NativeVideoTagsBatchRequest(platformID: "youtube", items: [item])
        let reply = model.handleSharedHubRequest(.init(sourcePeerID: "fixture-browser", requestID: UUID().uuidString,
            operation: .videoTagsBatch, bodyData: try JSONEncoder().encode(batch)))
        let response = try JSONDecoder().decode(NativeVideoTagsBatchResponse.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(reply.body)))
        XCTAssertEqual(response.items, [waiting])
        XCTAssertEqual(model.pendingCloudClassifications[key]?.nextAttemptAt, deadline)
        let before = await gate.started
        XCTAssertEqual(before, 0)

        // UI autosave can submit a concurrency change in the same turn as a
        // cap increase. The newest settings task must still wake the waiter.
        try model.saveChatGPTUsageLimit(2)
        model.saveClassificationSettings(enabled: true, maximumConcurrentTaggingRequests: 2)
        await model.clientSettingsTask?.value
        let appliedLimit = await client.classificationConcurrencyLimit()
        XCTAssertEqual(appliedLimit, 2)
        try await eventually { await gate.started == 1 }
        XCTAssertEqual(hub.items.last, .init(entryID: item.entryID, tags: [], pending: true))
        XCTAssertTrue(try pull(model).pending)
        try assertConservativeReservation(model)
        await gate.releaseAll()
        try await eventually { hub.items.last?.tags.map(\.id) == ["games"] }
        XCTAssertNil(hub.items.last?.failureCode)
        XCTAssertFalse(try pull(model).pending)
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        let after = await gate.started
        XCTAssertEqual(after, 1)
    }

    func testReservationPrecedesModelDispatchAndSurvivesShutdownRestart() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate)
        try await observeLimitedItem(model)
        await client.setDailyRequestLimit(nil)
        model.wakePendingClassificationRecovery()
        try await eventually { await gate.started == 1 }
        try assertConservativeReservation(model)
        XCTAssertNil(model.pendingCloudClassifications[key]?.nextAttemptAt)
        await model.shutdown()
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        let (reopened, _, _) = try await makeModel(gate: gate, limited: false)
        try assertConservativeReservation(reopened)
        XCTAssertFalse(try pull(reopened).pending)
        XCTAssertEqual(try pull(reopened).failureCode, .limitReached)
        reopened.wakePendingClassificationRecovery()
        reopened.runPendingClassificationRecovery(now: .distantFuture)
        let calls = await gate.started
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(reopened.pendingCloudClassifications.isEmpty)
    }

    func testDisconnectCancelsDispatchedRecoveryWithoutStuckPendingOrReconnectReplay() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate)
        try await observeLimitedItem(model)
        let idle = expectation(description: "Disconnect settles dispatched recovery")
        model.classificationCoalescer.onIdle = { idle.fulfill() }
        await client.setDailyRequestLimit(nil)
        model.wakePendingClassificationRecovery()
        try await eventually { await gate.started == 1 }
        try await client.disconnect()
        await model.refreshChatGPTStatus()
        await fulfillment(of: [idle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        try assertConservativeReservation(model)
        // Restore only this synthetic account fixture, as a successful same-
        // identity reconnect would do. No sign-in page or real account is used.
        let reconnected = try makeClient(at: directory, gate: gate, limited: false)
        model.chatGPTClient = reconnected
        model.coordinator?.setCloudEngineResolver(reconnected)
        await model.refreshChatGPTStatus()
        XCTAssertFalse(try pull(model).pending)
        XCTAssertEqual(try pull(model, newAppearance: true).failureCode, .limitReached)
        model.runPendingClassificationRecovery(now: .distantFuture)
        let calls = await gate.started
        XCTAssertEqual(calls, 1)
        XCTAssertNil(model.classificationRecoveryTask)
    }

    func testFailedReservationPreservesFutureSchemaAndDoesNotDispatchUntilSaveSucceeds() async throws {
        let gate = ReservationResponseGate()
        let (model, client, _) = try await makeModel(gate: gate)
        try await observeLimitedItem(model)
        let path = directory.appendingPathComponent("classification-failures.json")
        let original = try Data(contentsOf: path)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var metadata = try XCTUnwrap(object["storageMetadata"] as? [String: Any])
        metadata["schemaVersion"] = 999
        object["storageMetadata"] = metadata
        let future = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try future.write(to: path, options: .atomic)
        await client.setDailyRequestLimit(nil)
        model.wakePendingClassificationRecovery()
        model.runPendingClassificationRecovery(now: .distantFuture)
        let callsBefore = await gate.started
        XCTAssertEqual(callsBefore, 0)
        XCTAssertEqual(try Data(contentsOf: path), future)
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWithoutDispatch == true)
        XCTAssertNotNil(model.pendingCloudClassifications[key]?.nextAttemptAt)
        XCTAssertTrue(model.inFlightVideoClassifications.isEmpty)
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        try original.write(to: path, options: .atomic)
        let idle = expectation(description: "Recovered storage permits one model attempt")
        model.classificationCoalescer.onIdle = { idle.fulfill() }
        model.wakePendingClassificationRecovery()
        try await eventually { await gate.started == 1 }
        try assertConservativeReservation(model)
        await gate.releaseAll()
        await fulfillment(of: [idle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        XCTAssertNil(model.coordinator?.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
    }

    func testUndispatchedReservedAdmissionRecoversAfterSameIdentityReconnect() async throws {
        let gate = ReservationResponseGate()
        let (model, client, entries) = try await makeModel(gate: gate)
        try await observeLimitedItem(model)
        let unseenKey = VaultClassifierViewModel.inFlightKey("youtube", second.entryID)
        model.failedCloudClassifications[unseenKey] = .init(platform: "youtube", item: second,
            code: .connectionIssue, retryWithoutDispatch: true)
        XCTAssertTrue(model.persistFailedClassifications())
        await client.setDailyRequestLimit(nil)
        let type = try XCTUnwrap(model.coordinator?.snapshot().workspaceCatalog.classifierTypes.first)
        let blockingEngine = try await client.resolveCloudEngine(for: type)
        let request = LLMClassificationRequest(staticPrefix: "Taxonomy: Games\n" + ClassificationReplyFormat.current.rule,
            dynamicSuffix: "Title: Occupies the account slot\n" + ClassificationReplyFormat.current.runway,
            allowedTagNames: ["Games"], maximumTags: 1)
        let blocking = Task { try await blockingEngine.classify(request) }
        defer { blocking.cancel() }
        try await eventually { await gate.started == 1 }
        let interrupted = expectation(description: "Undispatched reservation survives disconnect")
        model.classificationCoalescer.onIdle = { interrupted.fulfill() }
        model.wakePendingClassificationRecovery()
        try await eventually { await entries.count == 2 }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(model.activeClassificationTasks.count, 1)
        try assertConservativeReservation(model)
        let callsBeforeDisconnect = await gate.started
        XCTAssertEqual(callsBeforeDisconnect, 1, "The observed retry is waiting behind the external active request.")
        try await client.disconnect()
        await model.refreshChatGPTStatus()
        do { _ = try await blocking.value; XCTFail("Dispatched blocker must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [interrupted], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        let restored = try XCTUnwrap(model.classificationFailureStore?.load(coordinator: XCTUnwrap(model.coordinator))[key])
        XCTAssertEqual(restored.code, .limitReached, "Cancellation does not replace the historical failure.")
        XCTAssertTrue(restored.retryWithoutDispatch == true)
        XCTAssertFalse(restored.retryWhenSeen ?? true)
        XCTAssertNotNil(model.pendingCloudClassifications[key]?.nextAttemptAt)
        XCTAssertTrue(model.activeClassificationTasks.isEmpty)
        XCTAssertNotEqual(model.issue, CancellationError().localizedDescription)
        let reconnected = try makeClient(at: directory, gate: gate, limited: false)
        let reconnectedStatus = await reconnected.status()
        XCTAssertEqual(reconnectedStatus.accountID, type.chatGPT.accountID)
        model.chatGPTClient = reconnected
        model.coordinator?.setCloudEngineResolver(reconnected)
        let recovered = expectation(description: "Same-identity reconnect recovers only the observed waiter")
        model.classificationCoalescer.onIdle = { recovered.fulfill() }
        await model.refreshChatGPTStatus()
        try await eventually { await gate.started == 2 }
        try assertConservativeReservation(model)
        await gate.releaseAll()
        await fulfillment(of: [recovered], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        let calls = await gate.started
        XCTAssertEqual(calls, 2, "Only the blocker and the later recovered item reached HTTP.")
        XCTAssertNil(model.coordinator?.flushPendingPublication())
        model.refreshStoragePublicationStatus()
        XCTAssertNil(model.failedCloudClassifications[key])
        XCTAssertTrue(model.pendingCloudClassifications.isEmpty)
        XCTAssertEqual(model.coordinator?.cachedVideoTags(platformID: "youtube", entryID: item.entryID)?.tags.map(\.id), ["games"])
        XCTAssertNotNil(model.failedCloudClassifications[unseenKey], "Reconnect must not activate old unseen history.")
    }

    func testMalformedReappearanceReservesEligibilityBeforeDispatchedRetry() async throws {
        let gate = ReservationResponseGate()
        let (model, _, _) = try await makeModel(gate: gate, limited: false, malformedFirst: true)
        let firstIdle = expectation(description: "First malformed answer settles")
        model.classificationCoalescer.onIdle = { firstIdle.fulfill() }
        _ = try pull(model, newAppearance: true)
        await fulfillment(of: [firstIdle], timeout: 3)
        model.classificationCoalescer.onIdle = nil
        XCTAssertTrue(model.failedCloudClassifications[key]?.retryWhenSeen == true)
        XCTAssertTrue(try pull(model, newAppearance: true).pending)
        try await eventually { await gate.started == 2 }
        try assertConservativeReservation(model, code: .invalidResponse)
        await model.shutdown()
        let (reopened, _, _) = try await makeModel(gate: gate, limited: false)
        XCTAssertEqual(try pull(reopened, newAppearance: true).failureCode, .invalidResponse)
        let calls = await gate.started
        XCTAssertEqual(calls, 2)
    }

    func testPauseModelAndTreeChangesCancelAccountAdmissionBeforeSecondDispatch() async throws {
        for change in ["pause", "model", "tree"] {
            let gate = ReservationResponseGate()
            let (model, _, entries) = try await makeModel(gate: gate, limited: false,
                location: directory.appendingPathComponent(change))
            let idle = expectation(description: "Obsolete admission settles: \(change)")
            model.classificationCoalescer.onIdle = { idle.fulfill() }
            model.queueVideoClassification(platformID: "youtube", items: [item, second])
            try await eventually {
                let started = await gate.started
                let entered = await entries.count
                return started == 1 && entered == 2
            }
            // Both real engines entered; the account's single admission slot is
            // occupied by the gated request while its sibling waits.
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(model.activeClassificationTasks.count, 2)
            let coordinator = try XCTUnwrap(model.coordinator)
            var catalog = coordinator.snapshot().workspaceCatalog
            switch change {
            case "pause": catalog.classifierTypes[0].isPaused = true
            case "model": catalog.classifierTypes[0].chatGPT.model = "changed-model"
            case "tree":
                let index = try XCTUnwrap(catalog.trees.firstIndex { $0.id == "reservation-tree" })
                catalog.trees[index].revision += 1
                catalog.classifierTypes[0].treeRevision = catalog.trees[index].revision
            default: XCTFail("Unknown mutation")
            }
            try coordinator.updateWorkspaceCatalog(catalog)
            model.refreshLocalState()
            await gate.releaseAll()
            await fulfillment(of: [idle], timeout: 3)
            model.classificationCoalescer.onIdle = nil
            let calls = await gate.started
            XCTAssertEqual(calls, 1, change)
            XCTAssertTrue(model.activeClassificationTasks.isEmpty, change)
            XCTAssertTrue(model.inFlightVideoClassifications.isEmpty, change)
            XCTAssertTrue(model.pendingCloudClassifications.isEmpty, change)
            XCTAssertTrue(model.failedCloudClassifications.isEmpty, "Cancellation is not a new failure: \(change)")
            XCTAssertTrue(coordinator.snapshot().workspaceCatalog.videoClassifications.isEmpty, change)
        }
    }
}
