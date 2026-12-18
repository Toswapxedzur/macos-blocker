import Foundation
import XCTest
@testable import VaultClassifierCore
@testable import VaultClassifierResearch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class RecoveryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z")!
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private final class RecoveryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var models = 0
    private var renewals = 0
    func record(_ request: URLRequest) -> Int {
        lock.withLock {
            if request.url?.host == "auth.openai.com" { renewals += 1; return renewals }
            models += 1; return models
        }
    }
    var modelCount: Int { lock.withLock { models } }
    var renewalCount: Int { lock.withLock { renewals } }
}

/// Releases only the test's mocked response; it never blocks an actor thread.
/// Cancellation remains effective while waiting, so failed assertions can drain.
private actor RecoveryResponseGate {
    private var permits = 0
    private var open = false
    private(set) var started = 0
    private(set) var active = 0
    private(set) var peak = 0
    func begin() { started += 1; active += 1; peak = max(peak, active) }
    func end() { active -= 1 }
    func release(_ count: Int = 1) { permits += count }
    func releaseAll() { open = true }
    func wait() async throws {
        while !open && permits == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        try Task.checkCancellation()
        if !open { permits -= 1 }
    }
}

final class ChatGPTRecoveryTests: XCTestCase {
    private enum FixtureError: Error { case waitExpired }

    private func directory(clock: RecoveryClock, expired: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try VaultPrivateFile.createDirectory(at: root)
        // Hermetic fixture only. Never reads or renews a real user's credentials.
        let fixture: [String: Any] = ["schemaVersion": 1, "clientID": "oaiapp_recovery_fixture",
            "subject": "recovery-subject", "email": "recovery@example.invalid",
            "accessToken": "fixture-access", "refreshToken": "fixture-refresh", "idToken": "fixture-id",
            "scopes": [ChatGPTPlanProtocol.requiredPlanScope],
            "expiresAt": clock.now().addingTimeInterval(expired ? -10 : 3600).timeIntervalSinceReferenceDate]
        let data = try JSONSerialization.data(withJSONObject: fixture)
        #if os(Windows)
        try VaultPrivateFile.protectedData(data).write(to: root.appendingPathComponent("account.json"))
        #else
        try data.write(to: root.appendingPathComponent("account.json"))
        #endif
        try VaultPrivateFile.restrict(root.appendingPathComponent("account.json"))
        return root
    }

    private func request(_ title: String = "Chess") -> LLMClassificationRequest {
        .init(staticPrefix: "Taxonomy: Games\n" + ClassificationReplyFormat.current.rule,
              dynamicSuffix: "Title: " + title + "\n" + ClassificationReplyFormat.current.runway,
              allowedTagNames: ["Games"], maximumTags: 3)
    }

    private func engine(_ client: ChatGPTAccountClient) async -> ChatGPTClassificationEngine {
        let status = await client.status()
        return .init(client: client, configuration: .init(accountID: status.accountID, model: "fixture"), modelVersion: "fixture/v1")
    }

    private func completed(_ text: String = #"{"items":[{"index":0,"tags":[{"name":"Games","confidence":5}]}]}"#) throws -> Data {
        let event: [String: Any] = ["type": "response.completed", "response": ["status": "completed",
            "output": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]]]]
        return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event)) + Data("\n\n".utf8)
    }

    private var renewedCredential: Data {
        Data(#"{"access_token":"fixture-renewed","refresh_token":"fixture-renewed-refresh","token_type":"bearer","expires_in":3600}"#.utf8)
    }

    private func eventually(_ condition: @escaping () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Mock transport did not reach the expected state", file: file, line: line)
        throw FixtureError.waitExpired
    }

    func testLostTransportOnlyRetriesIfNoOutputAndKeepsCompleteReply() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            switch calls.record(request) {
            case 1: return // empty EOF
            case 2: break // connection lost before any output
            case 3: try consume(Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"part\"}\n\n".utf8))
            case 4: try consume(Data("data: {\"type\":\"response.incomplete\"}\n\n".utf8))
            default: try consume(stream)
            }
            throw URLError(.networkConnectionLost)
        }, now: { clock.now() })
        let classifier = await engine(client)
        for eligible in [true, true, false, false] {
            do { _ = try await classifier.classify(request()); XCTFail("Unexpected success") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertTrue(failure.dispatched)
                XCTAssertEqual(failure.missingAnswer, eligible)
            }
        }
        let result = try await classifier.classify(request())
        XCTAssertEqual(result.tags.map(\.name), ["Games"])
        let status = await client.status()
        XCTAssertEqual(status.requestsToday, 5)
        XCTAssertEqual(calls.modelCount, 5)
    }

    func testProviderLimitAfterOutputPreservesCooldownWithoutReplayingCard() async throws {
        let clock = RecoveryClock()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, http: .init { _, consume in
            try consume(Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"part\"}\n\n".utf8))
            try consume(Data("data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"rate_limit_exceeded\"}}}\n\n".utf8))
        }, now: { clock.now() })
        let classifier = await engine(client)
        do { _ = try await classifier.classify(request()); XCTFail("Unexpected success") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched)
            XCTAssertFalse(failure.missingAnswer)
            XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.kind, .rateLimited)
        }
        let status = await client.status()
        XCTAssertNotNil(status.recoveryAt)
        XCTAssertEqual(status.requestsToday, 1)
    }

    func testTemporaryProviderWaitSurvivesRestartAndExpiresWithoutRepair() async throws {
        for status in [429, 503, 200] {
            let code = status == 200 ? "subscription_sharing_usage_limit_exceeded" : nil
            let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
            let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
            let until = clock.now().addingTimeInterval(180)
            func client() throws -> ChatGPTAccountClient {
                try ChatGPTAccountClient(directory: root, http: .init { request, consume in
                    if calls.record(request) == 1 { throw ChatGPTProviderFailure(statusCode: status, code: code, retryAfter: until) }
                    try consume(stream)
                }, now: { clock.now() })
            }
            let first = try await engine(client())
            do { _ = try await first.classify(request()); XCTFail("Expected temporary failure") }
            catch { XCTAssertTrue(try XCTUnwrap(error as? ChatGPTClassificationFailure).missingAnswer) }
            let next = try client()
            let classifier = await engine(next)
            clock.advance(179)
            do { _ = try await classifier.classify(request()); XCTFail("Bypassed provider wait") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched)
                XCTAssertEqual(failure.retryAt, until)
                let reason = try XCTUnwrap(failure.underlying as? ChatGPTProviderFailure)
                XCTAssertEqual(reason.statusCode, status)
                if status == 200 { XCTAssertEqual(reason.kind, .usageLimit) }
            }
            XCTAssertEqual(calls.modelCount, 1)
            clock.advance(1)
            let result = try await classifier.classify(request())
            XCTAssertEqual(result.tags.map(\.name), ["Games"])
            XCTAssertEqual(calls.modelCount, 2)
        }
    }

    func testAdmissionDenialRestoresDailySlotButRequiresRepairAcrossRepeatedAttempts() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 1, http: .init { request, consume in
            if calls.record(request) <= 2 {
                throw ChatGPTProviderFailure(statusCode: 403, code: "subscription_sharing_user_not_eligible")
            }
            try consume(stream)
        }, now: { clock.now() })
        let classifier = await engine(client)
        for attempt in 1...2 {
            do { _ = try await classifier.classify(request()); XCTFail("Expected denial") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, true) }
            let held = await client.status()
            XCTAssertTrue(held.needsRetry)
            XCTAssertEqual(held.requestsToday, 0)
            clock.advance(300)
            do { _ = try await classifier.classify(request("Another video")); XCTFail("Expected hold") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, false) }
            XCTAssertEqual(calls.modelCount, attempt)
            await client.retryFailedRequests()
        }
        let result = try await classifier.classify(request())
        XCTAssertEqual(result.tags.map(\.name), ["Games"])
        let final = await client.status()
        XCTAssertEqual(final.requestsToday, 1)
        XCTAssertEqual(calls.modelCount, 3)
        await client.shutdown()
        let reopened = try ChatGPTAccountClient(directory: root, now: { clock.now() })
        let saved = await reopened.status()
        XCTAssertEqual(saved.requestsToday, 1)
        await reopened.shutdown()
    }

    func testAmbiguousOutcomesDoNotReleaseReservedUsage() async throws {
        for status in [200, 402, 403, 429, 503] {
            let clock = RecoveryClock(), calls = RecoveryCalls()
            let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
            let client = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 1, http: .init { request, consume in
                _ = calls.record(request)
                if status == 403 { try consume(Data("data: ".utf8)) }
                throw ChatGPTProviderFailure(statusCode: status, code: "subscription_sharing_user_not_eligible")
            }, now: { clock.now() })
            let classifier = await engine(client)
            do { _ = try await classifier.classify(request()); XCTFail("Expected failure") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, true) }
            let failed = await client.status()
            XCTAssertEqual(failed.requestsToday, 1, "HTTP \(status)")
            await client.retryFailedRequests()
            clock.advance(180)
            do { _ = try await classifier.classify(request()); XCTFail("Daily limit must hold") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, false) }
            XCTAssertEqual(calls.modelCount, 1)
            await client.shutdown()
        }
    }

    func testRateLimitHonorsRetryAfterAndExplicitRetryCannotBypassIt() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let retryAt = clock.now().addingTimeInterval(120)
        let rejected = ChatGPTProviderFailure(statusCode: 429, code: "rate_limit_exceeded", requestID: "req_fixture", retryAfter: retryAt)
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            if calls.record(request) == 1 { throw rejected }
            try consume(stream)
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        do { _ = try await classifier.classify(item); XCTFail("First request must report the provider's rejection") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched); XCTAssertEqual(failure.underlying as? ChatGPTProviderFailure, rejected)
        }
        await client.retryFailedRequests()
        for offset in [0.0, 119.0] {
            clock.advance(offset)
            do { _ = try await classifier.classify(item); XCTFail("Cooldown must prevent a new dispatch") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertEqual(failure.retryAt, retryAt)
                XCTAssertEqual(failure.underlying as? ChatGPTProviderFailure, rejected)
            }
        }
        XCTAssertEqual(calls.modelCount, 1)
        let waiting = await client.status()
        XCTAssertFalse(waiting.needsRetry); XCTAssertEqual(waiting.recoveryAt, retryAt)
        clock.advance(1)
        let result = try await classifier.classify(item)
        XCTAssertEqual(result.tags.map(\.name), ["Games"]); XCTAssertEqual(calls.modelCount, 2)
        let recovered = await client.status()
        XCTAssertNil(recovered.recoveryAt); XCTAssertFalse(recovered.needsRetry); XCTAssertNil(recovered.issue)
        XCTAssertEqual(recovered.requestsToday, 2, "A rejected dispatched request still has unknown token use")
        var data = try Data(contentsOf: root.appendingPathComponent("last-request-failure.json"))
        #if os(Windows)
        data = try VaultPrivateFile.protectedData(data, decrypt: true)
        #endif
        let diagnostic = try JSONDecoder().decode(ChatGPTFailureDiagnostic.self, from: data)
        XCTAssertEqual(diagnostic.statusCode, 429); XCTAssertEqual(diagnostic.requestID, "req_fixture")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-access"))
        await client.shutdown()
        let restarted = try ChatGPTAccountClient(directory: root, http: .init { request, _ in
            calls.record(request); XCTFail("Reading saved diagnostics must not dispatch a request")
        }, now: { clock.now() })
        let restored = await restarted.status()
        XCTAssertEqual(restored.lastProviderFailure, rejected)
        XCTAssertEqual(restored.lastProviderFailureAt, retryAt.addingTimeInterval(-120))
        XCTAssertEqual(restored.requestsToday, 2); XCTAssertEqual(calls.modelCount, 2)
        await restarted.shutdown()
    }

    func testSuccessfulCustomRuleRequestDoesNotClearTaggingCooldown() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), ruleStream = try completed("A rule answer")
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let retryAt = clock.now().addingTimeInterval(120)
        let rejected = ChatGPTProviderFailure(statusCode: 429, code: "rate_limit_exceeded", retryAfter: retryAt)
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            if calls.record(request) == 1 { throw rejected }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertNil(body["text"], "The request admitted during tagging cooldown must be the explicit custom-rule call")
            try consume(ruleStream)
        }, now: { clock.now() })
        let account = await client.status()
        let configuration = ChatGPTClassificationSettings(accountID: account.accountID, model: "gpt-5", reasoningEffort: .low)
        let classifier = ChatGPTClassificationEngine(client: client, configuration: configuration, modelVersion: "fixture/v1")
        do { _ = try await classifier.classify(request()); XCTFail("Initial tagging request must be rejected") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched); XCTAssertEqual(failure.underlying as? ChatGPTProviderFailure, rejected)
        }
        let input = try RuleAIInput(payload: #"{"model":"chatgpt:gpt-5","prompt":"Answer the explicit rule request"}"#)
        let reply = try await client.generateForRule(configuration: classifier.configuration, input: input)
        XCTAssertEqual(reply.text, "A rule answer")
        let afterRule = await client.status()
        XCTAssertEqual(afterRule.recoveryAt, retryAt)
        XCTAssertEqual(afterRule.lastProviderFailure, rejected)
        do { _ = try await classifier.classify(request("another item")); XCTFail("Rule success must not reopen automatic tagging") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertFalse(failure.dispatched); XCTAssertEqual(failure.retryAt, retryAt)
            XCTAssertEqual(failure.underlying as? ChatGPTProviderFailure, rejected)
        }
        XCTAssertEqual(calls.modelCount, 2)
        await client.shutdown()
    }

    func testPredispatchRenewalBackoffIsSharedUnboundedAndLaterRecovers() async throws {
        try await checkRenewalBackoff(statusCode: 503)
    }

    func testRestartHoldsOtherCardsAndRepairKeepsDeadlineAcrossAnotherRestart() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let until = clock.now().addingTimeInterval(120)
        let http = ChatGPTHTTPClient { req, consume in
            if calls.record(req) == 1 { throw ChatGPTProviderFailure(statusCode: 403, retryAfter: until) }
            try consume(stream)
        }
        let first = try ChatGPTAccountClient(directory: root, http: http, now: { clock.now() })
        do { _ = try await engine(first).classify(request()); XCTFail("Expected denial") } catch {}
        await first.shutdown()
        // Last-error diagnostics are not the source of the admission policy.
        try FileManager.default.removeItem(at: root.appendingPathComponent("last-request-failure.json"))
        let held = try ChatGPTAccountClient(directory: root, http: http, now: { clock.now() })
        let status = await held.status()
        XCTAssertTrue(status.needsRetry)
        XCTAssertEqual(status.recoveryAt, until)
        do { _ = try await engine(held).classify(request("B")); XCTFail("Account must remain held") }
        catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, false) }
        await held.retryFailedRequests()
        await held.shutdown()
        let repaired = try ChatGPTAccountClient(directory: root, http: http, now: { clock.now() })
        let waiting = await repaired.status()
        XCTAssertFalse(waiting.needsRetry)
        XCTAssertEqual(waiting.recoveryAt, until)
        clock.advance(119)
        do { _ = try await engine(repaired).classify(request("B")); XCTFail("Provider wait still applies") }
        catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.retryAt, until) }
        XCTAssertEqual(calls.modelCount, 1)
        clock.advance(1)
        _ = try await engine(repaired).classify(request("B"))
        let done = await repaired.status()
        XCTAssertEqual(done.requestsToday, 1)
        XCTAssertEqual(calls.modelCount, 2)
        await repaired.shutdown()
    }

    func testDisconnectDuringDefinitiveDenialReleasesOnlyItsOwnSlot() async throws {
        let clock = RecoveryClock(), gate = RecoveryResponseGate()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, http: .init { _, _ in
            await gate.begin()
            // Simulate a completed 403 whose actor callback races disconnect.
            while !Task.isCancelled { await Task.yield() }
            throw ChatGPTProviderFailure(statusCode: 403)
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        let task = Task { try await classifier.classify(item) }
        defer { task.cancel() }
        try await eventually { await gate.started == 1 }
        try await client.disconnect()
        do { _ = try await task.value; XCTFail("Disconnected caller cannot receive a result") }
        catch { XCTAssertTrue(error is CancellationError) }
        let status = await client.status()
        XCTAssertFalse(status.connected)
        XCTAssertFalse(status.needsRetry)
        XCTAssertEqual(status.requestsToday, 0)
        await client.shutdown()
        let reopened = try ChatGPTAccountClient(directory: root, now: { clock.now() })
        let saved = await reopened.status()
        XCTAssertEqual(saved.requestsToday, 0)
        XCTAssertFalse(saved.needsRetry)
        await reopened.shutdown()
    }

    func testLateAdmissionDenialCannotEraseConcurrentSuccessOrNextDayUsage() async throws {
        for newDay in [false, true] {
            let clock = RecoveryClock(), calls = RecoveryCalls(), gate = RecoveryResponseGate()
            let stream = try completed()
            let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
            let renewed = renewedCredential
            let client = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 2, maximumConcurrentClassifications: 2,
                http: .init { request, consume in
                    if request.url == ChatGPTPlanProtocol.tokenEndpoint { try consume(renewed); return }
                    if calls.record(request) == 1 {
                        await gate.begin(); try await gate.wait()
                        throw ChatGPTProviderFailure(statusCode: 403)
                    }
                    try consume(stream)
                }, now: { clock.now() })
            let classifier = await engine(client), slow = request("Late refusal")
            let late = Task { try await classifier.classify(slow) }
            defer { late.cancel() }
            try await eventually { await gate.started == 1 }
            if newDay { clock.advance(86_400) }
            _ = try await classifier.classify(request("Other success"))
            let during = await client.status()
            XCTAssertEqual(during.requestsToday, newDay ? 1 : 2)
            await gate.releaseAll()
            do { _ = try await late.value; XCTFail("Expected 403") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, true) }
            let after = await client.status()
            XCTAssertEqual(after.requestsToday, 1)
            XCTAssertTrue(after.needsRetry)
            await client.shutdown()
            let reopened = try ChatGPTAccountClient(directory: root, now: { clock.now() })
            let saved = await reopened.status()
            XCTAssertEqual(saved.requestsToday, 1)
            await reopened.shutdown()
        }
    }

    func testRejectedSlotCannotOverwriteChangedLedger() async throws {
        let clock = RecoveryClock()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let usage = root.appendingPathComponent("usage.json")
        let future = Data(#"{"schemaVersion":42,"requests":9,"day":"2026-11-30"}"#.utf8)
        let client = try ChatGPTAccountClient(directory: root, http: .init { _, _ in
            try future.write(to: usage, options: .atomic)
            throw ChatGPTProviderFailure(statusCode: 403)
        }, now: { clock.now() })
        let classifier = await engine(client)
        do { _ = try await classifier.classify(request()); XCTFail("Expected 403") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, 403)
        }
        XCTAssertEqual(try Data(contentsOf: usage), future)
        let held = await client.status()
        XCTAssertEqual(held.requestsToday, 1)
        XCTAssertTrue(held.needsRetry)
        XCTAssertNotEqual(held.issue, held.lastProviderFailure?.localizedDescription)
        await client.shutdown()
    }

    func testAdmissionDenialRequiresRepairAndHonorsRetryAfter() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let until = clock.now().addingTimeInterval(90)
        let denial = ChatGPTProviderFailure(statusCode: 403, retryAfter: until)
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            if calls.record(request) == 1 { throw denial }
            try consume(stream)
        }, now: { clock.now() })
        let classifier = await engine(client)
        do { _ = try await classifier.classify(request("First")); XCTFail("Expected denial") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched)
            XCTAssertNil(failure.retryAt)
        }
        let waiting = await client.status()
        XCTAssertEqual(waiting.recoveryAt, until)
        XCTAssertTrue(waiting.needsRetry)
        XCTAssertEqual(waiting.requestsToday, 0)
        await client.retryFailedRequests()
        clock.advance(89)
        do { _ = try await classifier.classify(request("Second")); XCTFail("Server wait still active") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertFalse(failure.dispatched)
            XCTAssertEqual(failure.retryAt, until)
        }
        XCTAssertEqual(calls.modelCount, 1)
        clock.advance(1)
        let result = try await classifier.classify(request("Second"))
        XCTAssertEqual(result.tags.map(\.name), ["Games"])
        XCTAssertEqual(calls.modelCount, 2)
        await client.shutdown()
    }

    func testDeniedRenewalSharesBackoffWithoutFreezingTheAccount() async throws {
        try await checkRenewalBackoff(statusCode: 402)
        try await checkRenewalBackoff(statusCode: 403)
    }

    private func checkRenewalBackoff(statusCode: Int) async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed(), token = renewedCredential
        let root = try directory(clock: clock, expired: true); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            let count = calls.record(request)
            if request.url?.host == "auth.openai.com" {
                if count <= 6 { throw ChatGPTProviderFailure(statusCode: statusCode) }
                try consume(token)
            } else { try consume(stream) }
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        for (index, delay) in [2.0, 5.0, 10.0, 30.0, 60.0, 60.0].enumerated() {
            let expected = clock.now().addingTimeInterval(delay)
            let failures = await withTaskGroup(of: ChatGPTClassificationFailure?.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        do { _ = try await classifier.classify(item); return nil }
                        catch { return error as? ChatGPTClassificationFailure }
                    }
                }
                var result: [ChatGPTClassificationFailure?] = []
                for await failure in group { result.append(failure) }
                return result
            }
            XCTAssertEqual(failures.count, 4)
            for result in failures {
                let failure = try XCTUnwrap(result)
                XCTAssertFalse(failure.dispatched); XCTAssertEqual(failure.retryAt, expected)
                XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, statusCode)
            }
            XCTAssertEqual(calls.renewalCount, index + 1, "Parallel waiting videos must not stampede token renewal")
            XCTAssertEqual(calls.modelCount, 0)
            let status = await client.status()
            XCTAssertFalse(status.needsRetry)
            XCTAssertEqual(status.requestsToday, 0); XCTAssertEqual(status.recoveryAt, expected)
            clock.advance(delay)
        }
        let result = try await classifier.classify(item)
        XCTAssertEqual(result.tags.map(\.name), ["Games"])
        XCTAssertEqual(calls.renewalCount, 7); XCTAssertEqual(calls.modelCount, 1)
        let recovered = await client.status()
        XCTAssertNil(recovered.recoveryAt); XCTAssertFalse(recovered.needsRetry)
        await client.shutdown()
    }

    func testOverlappingDenialCannotShortenRateLimitOrMaskSignIn() async throws {
        for first in [401, 429, 403] {
            let clock = RecoveryClock(), calls = RecoveryCalls(), gate = RecoveryResponseGate()
            let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
            let until = clock.now().addingTimeInterval(120)
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, _ in
                let late = calls.record(request) == 1
                if late { await gate.begin(); try await gate.wait() }
                let code = late ? (first == 403 ? 429 : 403) : first
                throw ChatGPTProviderFailure(statusCode: code, retryAfter: code == 429 ? until : nil)
            }, now: { clock.now() })
            let classifier = await engine(client), slow = request("late response")
            let late = Task { try await classifier.classify(slow) }
            do {
                try await eventually { await gate.started == 1 }
                do { _ = try await classifier.classify(request()); XCTFail("Expected refusal") }
                catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, true) }
                await gate.releaseAll()
                do { _ = try await late.value; XCTFail("Expected late refusal") }
                catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.dispatched, true) }
                if first == 401 {
                    let status = await client.status()
                    XCTAssertTrue(status.needsRetry)
                    XCTAssertEqual(status.issue, ChatGPTProviderFailure(statusCode: 401).localizedDescription)
                } else {
                    let reopened = try ChatGPTAccountClient(directory: root, now: { clock.now() })
                    let restored = await reopened.status()
                    XCTAssertTrue(restored.needsRetry)
                    XCTAssertEqual(restored.recoveryAt, until)
                    await reopened.shutdown()
                    await client.retryFailedRequests()
                    clock.advance(119)
                    do { _ = try await classifier.classify(request("new card")); XCTFail("Must honor Retry-After") }
                    catch {
                        let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                        XCTAssertFalse(failure.dispatched)
                        XCTAssertEqual(failure.retryAt, until)
                        XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, 429)
                    }
                }
                XCTAssertEqual(calls.modelCount, 2)
            } catch {
                await gate.releaseAll(); late.cancel(); await client.shutdown(); throw error
            }
            await client.shutdown()
        }
    }

    func testLateSuccessCannotEraseAParallelRateLimitCooldown() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), gate = RecoveryResponseGate(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let retryAt = clock.now().addingTimeInterval(120)
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            calls.record(request)
            if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("slow-response") {
                await gate.begin()
                do { try await gate.wait(); try consume(stream); await gate.end() }
                catch { await gate.end(); throw error }
            } else { throw ChatGPTProviderFailure(statusCode: 429, retryAfter: retryAt) }
        }, now: { clock.now() })
        let classifier = await engine(client), slowRequest = request("slow-response")
        let slow = Task { try await classifier.classify(slowRequest) }
        do {
            try await eventually { await gate.started == 1 }
            do { _ = try await classifier.classify(request("rate-limited")); XCTFail("Parallel request must fail") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertTrue(failure.dispatched); XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, 429)
            }
            await gate.release()
            _ = try await slow.value
            let status = await client.status()
            XCTAssertEqual(status.recoveryAt, retryAt)
            do { _ = try await classifier.classify(request()); XCTFail("Older success cannot reopen the account") }
            catch { XCTAssertEqual((error as? ChatGPTClassificationFailure)?.retryAt, retryAt) }
            XCTAssertEqual(calls.modelCount, 2)
        } catch {
            await gate.releaseAll(); slow.cancel(); await client.shutdown(); throw error
        }
        await client.shutdown()
    }

    func testMalformedCompletedAnswerStopsOneAttemptAndLaterCallCanSucceed() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let malformed = try completed("not the requested JSON"), valid = try completed()
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            try consume(calls.record(request) == 1 ? malformed : valid)
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        do { _ = try await classifier.classify(item); XCTFail("Malformed answer must not be replaced by an immediate retry") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched); XCTAssertNil(failure.retryAt)
            XCTAssertEqual(failure.underlying as? CloudClassificationError, .invalidOutput)
        }
        XCTAssertEqual(calls.modelCount, 1)
        let failed = await client.status(); XCTAssertEqual(failed.requestsToday, 1)
        let next = try await classifier.classify(item)
        XCTAssertEqual(next.tags.map(\.name), ["Games"]); XCTAssertEqual(calls.modelCount, 2)
        await client.shutdown()
    }

    func testDispatchedTimeoutAndServerFailureEachStopAfterOneAttempt() async throws {
        for timeout in [true, false] {
            let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed()
            let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
                if calls.record(request) == 1 {
                    if timeout { throw URLError(.timedOut) }
                    throw ChatGPTProviderFailure(statusCode: 503)
                }
                try consume(stream)
            }, now: { clock.now() })
            let classifier = await engine(client), item = request()
            do { _ = try await classifier.classify(item); XCTFail("Unknown token usage forbids immediate replay") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertTrue(failure.dispatched); XCTAssertNil(failure.retryAt)
                if timeout { XCTAssertEqual((failure.underlying as? URLError)?.code, .timedOut) }
                else { XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, 503) }
            }
            XCTAssertEqual(calls.modelCount, 1)
            let status = await client.status()
            XCTAssertEqual(status.requestsToday, 1); XCTAssertFalse(status.needsRetry)
            let next = try await classifier.classify(item)
            XCTAssertEqual(next.tags.map(\.name), ["Games"]); XCTAssertEqual(calls.modelCount, 2)
            await client.shutdown()
        }
    }

    func testInvalidRefreshCredentialRemainsUserActionableWithoutRenewalLoop() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), stream = try completed(), token = renewedCredential
        let root = try directory(clock: clock, expired: true); defer { try? FileManager.default.removeItem(at: root) }
        let invalid = ChatGPTProviderFailure(statusCode: 400, code: "invalid_grant")
        let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
            let count = calls.record(request)
            if request.url?.host == "auth.openai.com" {
                if count == 1 { throw invalid }
                try consume(token)
            } else { try consume(stream) }
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        for _ in 0..<3 {
            do { _ = try await classifier.classify(item); XCTFail("Invalid credential requires recovery action") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNil(failure.retryAt)
                XCTAssertEqual(failure.underlying as? ChatGPTProviderFailure, invalid)
            }
        }
        let held = await client.status()
        XCTAssertTrue(held.needsRetry); XCTAssertNil(held.recoveryAt)
        XCTAssertTrue(held.issue?.contains("Sign in") == true)
        XCTAssertEqual(calls.renewalCount, 1); XCTAssertEqual(calls.modelCount, 0)
        await client.retryFailedRequests()
        let recovered = try await classifier.classify(item)
        XCTAssertEqual(recovered.tags.map(\.name), ["Games"])
        XCTAssertEqual(calls.renewalCount, 2); XCTAssertEqual(calls.modelCount, 1)
        await client.shutdown()
    }

    func testRecoveryAdmitsOneRequestThenGraduallyIncreasesConcurrency() async throws {
        let clock = RecoveryClock(), calls = RecoveryCalls(), gate = RecoveryResponseGate(), stream = try completed()
        let root = try directory(clock: clock); defer { try? FileManager.default.removeItem(at: root) }
        let client = try ChatGPTAccountClient(directory: root, maximumConcurrentClassifications: 4, http: .init { request, consume in
            if calls.record(request) == 1 { throw ChatGPTProviderFailure(statusCode: 429) }
            await gate.begin()
            do { try await gate.wait(); try consume(stream); await gate.end() }
            catch { await gate.end(); throw error }
        }, now: { clock.now() })
        let classifier = await engine(client), item = request()
        do { _ = try await classifier.classify(item); XCTFail("Initial request must establish a cooldown") }
        catch {
            let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
            XCTAssertTrue(failure.dispatched); XCTAssertEqual((failure.underlying as? ChatGPTProviderFailure)?.statusCode, 429)
        }
        clock.advance(60)
        var tasks = (0..<4).map { _ in Task { try await classifier.classify(item) } }
        do {
            for count in 1...4 {
                try await eventually { await gate.started == count }
                try await Task.sleep(nanoseconds: 40_000_000)
                let active = await gate.active, started = await gate.started
                XCTAssertEqual(active, 1); XCTAssertEqual(started, count, "Recovery must not restore a full burst")
                await gate.release()
            }
            for task in tasks { _ = try await task.value }
            let firstPeak = await gate.peak; XCTAssertEqual(firstPeak, 1)
            tasks = (0..<2).map { _ in Task { try await classifier.classify(item) } }
            try await eventually { await gate.started == 6 }
            let active = await gate.active, peak = await gate.peak
            XCTAssertEqual(active, 2); XCTAssertEqual(peak, 2)
            await gate.release(2)
            for task in tasks { _ = try await task.value }
            XCTAssertEqual(calls.modelCount, 7)
        } catch {
            await gate.releaseAll(); tasks.forEach { $0.cancel() }; await client.shutdown(); throw error
        }
        await client.shutdown()
    }
}
