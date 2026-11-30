import Foundation
import XCTest
@testable import VaultClassifierCore
@testable import VaultClassifierResearch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class AccountStoreCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var modelRequests = 0
    private var renewals = 0
    @discardableResult func record(_ request: URLRequest) -> Int {
        lock.withLock {
            if request.url?.host == "auth.openai.com" { renewals += 1; return renewals }
            modelRequests += 1; return modelRequests
        }
    }
    var models: Int { lock.withLock { modelRequests } }
    var refreshes: Int { lock.withLock { renewals } }
}

final class ChatGPTAccountStoreTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z")!
    private let usage = Data(#"{"schemaVersion":1,"day":"2026-11-30","requests":7}"#.utf8)
    private let welcome = Data(#"{"schemaVersion":1,"accounts":[]}"#.utf8)

    private func stored(_ data: Data) throws -> Data {
        #if os(Windows)
        return try VaultPrivateFile.protectedData(data)
        #else
        return data
        #endif
    }

    private func root(expired: Bool = false) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try VaultPrivateFile.createDirectory(at: root)
        let credential: [String: Any] = ["schemaVersion": 1, "clientID": "oaiapp_store_fixture", "subject": "fixture-subject",
            "email": "store@example.invalid", "accessToken": "fixture-access", "refreshToken": "fixture-refresh", "idToken": "fixture-id",
            "scopes": [ChatGPTPlanProtocol.requiredPlanScope], "expiresAt": now.addingTimeInterval(expired ? -10 : 3600).timeIntervalSinceReferenceDate]
        for (name, bytes) in ["account.json": try JSONSerialization.data(withJSONObject: credential), "usage.json": usage, "welcome.json": welcome] {
            let file = root.appendingPathComponent(name)
            try stored(bytes).write(to: file); try VaultPrivateFile.restrict(file)
        }
        return root
    }

    private func item() -> LLMClassificationRequest {
        .init(staticPrefix: "Taxonomy: Games\n" + ClassificationReplyFormat.current.rule,
              dynamicSuffix: "Title: Chess\n" + ClassificationReplyFormat.current.runway,
              allowedTagNames: ["Games"], maximumTags: 3)
    }

    private func engine(_ client: ChatGPTAccountClient) async -> ChatGPTClassificationEngine {
        let account = await client.status()
        return .init(client: client, configuration: .init(accountID: account.accountID, model: "gpt-5", reasoningEffort: .low), modelVersion: "fixture/v1")
    }

    private func stream() throws -> Data {
        let reply = #"{"items":[{"index":0,"tags":[{"name":"Games","confidence":5}]}]}"#
        let event: [String: Any] = ["type": "response.completed", "response": ["status": "completed",
            "output": [["type": "message", "role": "assistant", "content": [["type": "output_text", "text": reply]]]]]]
        return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event)) + Data("\n\n".utf8)
    }

    func testLateFutureAndMalformedWelcomeCannotBeOverwrittenByAcknowledgement() async throws {
        let invalid = [
            Data(#"{"schemaVersion":999,"accounts":["preserve-future"]}"#.utf8),
            Data(#"{"schemaVersion":1,"accounts":"preserve-malformed"}"#.utf8),
            Data("{incomplete".utf8),
        ]
        for replacement in invalid {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let calls = AccountStoreCalls(), instant = now
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, _ in
                calls.record(request); XCTFail("Acknowledgement must not contact a provider")
            }, now: { instant })
            let target = root.appendingPathComponent("welcome.json"), bytes = try stored(replacement)
            try bytes.write(to: target, options: .atomic)
            do { try await client.acknowledgePlanUsage(); XCTFail("Cached acknowledgement must refuse an unsupported destination") }
            catch { XCTAssertNotNil(error as? StorageSchemaError) }
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            let refused = await client.status(); XCTAssertTrue(refused.needsWelcome)
            XCTAssertEqual(calls.models, 0); XCTAssertEqual(calls.refreshes, 0)
            try stored(welcome).write(to: target, options: .atomic)
            try await client.acknowledgePlanUsage()
            let repaired = await client.status(); XCTAssertFalse(repaired.needsWelcome)
            await client.shutdown()
        }
    }

    func testLateUnsupportedUsageDoesNotDispatchOrConsumeAnInMemoryReservation() async throws {
        let invalid = [
            Data(#"{"schemaVersion":999,"day":"2026-11-30","requests":7,"future":"preserve"}"#.utf8),
            Data(#"{"schemaVersion":1,"day":"2026-11-30","requests":"malformed"}"#.utf8),
            Data(#"{"schemaVersion":1,"day":"2026-11-30","requests":-1}"#.utf8),
            Data("{incomplete".utf8),
        ]
        for replacement in invalid {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let calls = AccountStoreCalls(), instant = now, reply = try stream()
            let client = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 8, http: .init { request, consume in
                calls.record(request); try consume(reply)
            }, now: { instant })
            let classifier = await engine(client), target = root.appendingPathComponent("usage.json"), bytes = try stored(replacement)
            try bytes.write(to: target, options: .atomic)
            do { _ = try await classifier.classify(item()); XCTFail("Usage storage must be checked before dispatch") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNotNil(failure.underlying as? StorageSchemaError)
            }
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            let refused = await client.status(); XCTAssertEqual(refused.requestsToday, 7)
            XCTAssertEqual(calls.models, 0); XCTAssertEqual(calls.refreshes, 0)
            try stored(usage).write(to: target, options: .atomic)
            let result = try await classifier.classify(item())
            XCTAssertEqual(result.tags.map(\.name), ["Games"])
            let repaired = await client.status(); XCTAssertEqual(repaired.requestsToday, 8)
            XCTAssertEqual(calls.models, 1)
            await client.shutdown()
        }
    }

    func testLateAccountReplacementDuringRenewalPreservesBytesAndDoesNotPublishRotatedCredential() async throws {
        let invalid = [Data(#"{"schemaVersion":999,"future":"preserve-account"}"#.utf8), Data("{incomplete-account".utf8)]
        for replacement in invalid {
            let root = try root(expired: true); defer { try? FileManager.default.removeItem(at: root) }
            let target = root.appendingPathComponent("account.json"), original = try Data(contentsOf: target), bytes = try stored(replacement)
            let calls = AccountStoreCalls(), instant = now, reply = try stream()
            let renewal = Data(#"{"access_token":"fixture-rotated","refresh_token":"fixture-refresh-rotated","token_type":"bearer","expires_in":3600}"#.utf8)
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
                let count = calls.record(request)
                if request.url?.host == "auth.openai.com" {
                    if count == 1 { try bytes.write(to: target, options: .atomic) }
                    try consume(renewal)
                } else { try consume(reply) }
            }, now: { instant })
            let classifier = await engine(client)
            do { _ = try await classifier.classify(item()); XCTFail("Renewal must not overwrite a replacement account document") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNotNil(failure.underlying as? StorageSchemaError)
            }
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertEqual(calls.refreshes, 1); XCTAssertEqual(calls.models, 0)
            let refused = await client.status(); XCTAssertEqual(refused.requestsToday, 7)
            try original.write(to: target, options: .atomic)
            let result = try await classifier.classify(item())
            XCTAssertEqual(result.tags.map(\.name), ["Games"])
            XCTAssertEqual(calls.refreshes, 2, "Failed persistence must not publish the rotated token to memory")
            XCTAssertEqual(calls.models, 1)
            await client.shutdown()
        }
    }

    func testValidChangedOrDisappearedUsageIsNotReplacedFromAStaleSnapshot() async throws {
        for remove in [false, true] {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let calls = AccountStoreCalls(), instant = now, reply = try stream()
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in
                calls.record(request); try consume(reply)
            }, now: { instant })
            let classifier = await engine(client), target = root.appendingPathComponent("usage.json")
            let changed = try stored(Data(#"{"schemaVersion":1,"day":"2026-11-30","requests":8}"#.utf8))
            if remove { try FileManager.default.removeItem(at: target) }
            else { try changed.write(to: target, options: .atomic) }
            do { _ = try await classifier.classify(item()); XCTFail("A stale client cannot replace a changed destination") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNotNil(failure.underlying as? StorageSchemaError)
            }
            if remove { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
            else { XCTAssertEqual(try Data(contentsOf: target), changed) }
            let status = await client.status(); XCTAssertEqual(status.requestsToday, 7)
            XCTAssertEqual(calls.models, 0)
            await client.shutdown()
        }
    }

    func testDirectoryAndOversizedDestinationsAreRefusedWithoutConsumption() async throws {
        for directory in [false, true] {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let instant = now, calls = AccountStoreCalls(), reply = try stream()
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in calls.record(request); try consume(reply) }, now: { instant })
            let classifier = await engine(client), target = root.appendingPathComponent("usage.json")
            try FileManager.default.removeItem(at: target)
            let oversized = Data(repeating: 65, count: 262145)
            if directory { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
            else { try oversized.write(to: target) }
            do { _ = try await classifier.classify(item()); XCTFail("Invalid destination type or size must be refused") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNotNil(failure.underlying as? StorageSchemaError)
            }
            if directory {
                let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
                XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
            }
            else { XCTAssertEqual(try Data(contentsOf: target), oversized) }
            let status = await client.status(); XCTAssertEqual(status.requestsToday, 7)
            XCTAssertEqual(calls.models, 0)
            await client.shutdown()
        }
    }

    #if !os(Windows)
    func testLateSymlinkAndDanglingSymlinkCannotRedirectUsageWrite() async throws {
        for dangling in [false, true] {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let instant = now, calls = AccountStoreCalls(), reply = try stream()
            let client = try ChatGPTAccountClient(directory: root, http: .init { request, consume in calls.record(request); try consume(reply) }, now: { instant })
            let classifier = await engine(client), target = root.appendingPathComponent("usage.json")
            let outside = root.appendingPathComponent("preserve.json"), sentinel = Data("preserve-outside".utf8)
            if !dangling { try sentinel.write(to: outside) }
            try FileManager.default.removeItem(at: target)
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
            do { _ = try await classifier.classify(item()); XCTFail("A late symlink must not redirect or be replaced by a write") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTClassificationFailure)
                XCTAssertFalse(failure.dispatched); XCTAssertNotNil(failure.underlying as? StorageSchemaError)
            }
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: target.path), outside.path)
            if dangling { XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path)) }
            else { XCTAssertEqual(try Data(contentsOf: outside), sentinel) }
            let status = await client.status(); XCTAssertEqual(status.requestsToday, 7)
            XCTAssertEqual(calls.models, 0)
            await client.shutdown()
        }
    }
    #endif

    func testExplicitDisconnectStillDeletesAnUnsupportedAccountByUserChoice() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let instant = now
        let client = try ChatGPTAccountClient(directory: root, http: .init { _, _ in XCTFail("Disconnect is local") }, now: { instant })
        let target = root.appendingPathComponent("account.json")
        try stored(Data(#"{"schemaVersion":999,"future":"explicitly-disconnected"}"#.utf8)).write(to: target, options: .atomic)
        try await client.disconnect()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let status = await client.status(); XCTAssertFalse(status.connected)
        await client.shutdown()
    }
}
