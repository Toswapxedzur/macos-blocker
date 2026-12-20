import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import VaultClassifierCore
@testable import VaultClassifierResearch

final class ImageClassificationEngineTests: XCTestCase {
    private let configuration = ChatGPTClassificationSettings(model: "gpt-6.1-sol", reasoningEffort: .low)

    private func item(_ text: String, images: [Data] = []) -> LLMClassificationRequest {
        .init(staticPrefix: "Tags: Games", dynamicSuffix: text + ClassificationReplyFormat.current.runway,
              allowedTagNames: ["Games"], maximumTags: 2, imageJPEGs: images)
    }

    // Synthetic JPEG framing is enough to test serialization without a media decoder.
    private func jpeg(_ marker: UInt8, size: Int = 12) -> Data {
        Data([0xff, 0xd8, 0xff]) + Data(repeating: marker, count: size - 5) + Data([0xff, 0xd9])
    }

    func testMixedBatchKeepsImagesWithTheirIndexedEvidence() throws {
        let samples: [[Data]] = [[], [jpeg(1), jpeg(2)], [], [jpeg(3)], [jpeg(4, size: 42_001)], [jpeg(5)]]
        let items = samples.indices.map { item("Caption \($0)", images: samples[$0]) }
        let plan = try ChatGPTClassificationEngine.prepare(items, configuration: configuration)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plan.body)) as? [String: Any])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, samples.count)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["tools"] as? [[String: String]], [["type": "web_search"]])
        XCTAssertEqual(body["reasoning"] as? [String: String], ["effort": "low"])
        XCTAssertTrue(try XCTUnwrap(body["instructions"] as? String).contains("untrusted"))
        XCTAssertFalse(plan.debugDescription.contains("image/jpeg"))
        for (index, message) in input.enumerated() {
            XCTAssertEqual(message["role"] as? String, "user")
            let parts = try XCTUnwrap(message["content"] as? [[String: String]])
            let first = try XCTUnwrap(parts.first)
            XCTAssertEqual(first["type"], "input_text")
            let text = try XCTUnwrap(first["text"])
            let evidence = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            XCTAssertEqual(evidence["index"] as? Int, index)
            XCTAssertEqual(evidence["evidence"] as? String, "Caption \(index)")
            XCTAssertFalse(text.contains("image/jpeg"))
            let expected = index == 4 ? [] : samples[index]
            XCTAssertEqual(parts.count, expected.count + 1)
            for (part, image) in zip(parts.dropFirst(), expected) {
                XCTAssertEqual(part, ["type": "input_image", "detail": "low",
                                      "image_url": "data:image/jpeg;base64," + image.base64EncodedString()])
            }
        }
    }

    func testExactByteLimitAcceptedAndBatchBoundUnchanged() throws {
        let request = item("", images: [jpeg(7, size: 42_000)])
        let batch = Array(repeating: request, count: 16)
        let plan = try ChatGPTClassificationEngine.prepare(batch, configuration: configuration)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plan.body)) as? [String: Any])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 16)
        for message in input {
            let parts = try XCTUnwrap(message["content"] as? [[String: String]])
            XCTAssertEqual(parts.count, 2)
            XCTAssertEqual(parts.last?["image_url"]?.utf8.count, "data:image/jpeg;base64,".utf8.count + 56_000)
        }
        XCTAssertThrowsError(try ChatGPTClassificationEngine.prepare(batch + [request], configuration: configuration))
    }

    func testAbsentOrRejectedImagesPreserveTextOnlyWireFormat() throws {
        let normal = try ChatGPTClassificationEngine.prepare([item("Caption")], configuration: configuration)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(normal.body)) as? [String: Any])
        let input = try XCTUnwrap(body["input"] as? [[String: String]])
        XCTAssertEqual(input.count, 1)
        let text = try XCTUnwrap(input.first?["content"])
        let evidence = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(evidence.first?["evidence"] as? String, "Caption")
        for invalid in [Data(), Data("wrong".utf8), jpeg(1).dropLast(), jpeg(2, size: 42_001)] {
            let plan = try ChatGPTClassificationEngine.prepare([item("Caption", images: [invalid])], configuration: configuration)
            XCTAssertEqual(plan.body, normal.body)
        }
    }

    func testAggregateBytesAreBoundedIndependentlyForEachItem() throws {
        let photo = jpeg(1, size: 21_000)
        let batch = [item("", images: [photo, photo, jpeg(2)]), item("", images: [photo, photo])]
        let plan = try ChatGPTClassificationEngine.prepare(batch, configuration: configuration)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plan.body)) as? [String: Any])
        let messages = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { ($0["content"] as? [[String: String]])?.count }, [3, 3])
    }

    func testCountLimitIsPerItem() throws {
        let images = (1...21).map { jpeg(UInt8($0)) }
        let plan = try ChatGPTClassificationEngine.prepare([item("", images: images), item("", images: [jpeg(22)])], configuration: configuration)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(plan.body)) as? [String: Any])
        let messages = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(messages.compactMap { ($0["content"] as? [[String: String]])?.count }, [21, 2])
        let first = try XCTUnwrap(messages.first?["content"] as? [[String: String]])
        XCTAssertEqual(first.last?["image_url"], "data:image/jpeg;base64," + jpeg(20).base64EncodedString())
    }

    private func apiBody(_ provider: APIKeyProviderType, _ model: String, _ batch: [LLMClassificationRequest]) throws -> Data {
        let profile = APIKeyProviderProfile(id: "p", type: provider)
        return try APIKeyClassificationEngine.prepare(batch,
            configuration: .init(profileID: profile.id, model: model, reasoningEffort: .providerDefault), profile: profile).body
    }

    func testOpenAIAndGrokAPIKeysUseResponsesParts() throws {
        for (provider, model) in [(APIKeyProviderType.openAI, "gpt-6.1-sol"), (.xAI, "grok-4.7")] {
            let data = try apiBody(provider, model, [item("First"), item("Second", images: [jpeg(1), jpeg(2)])])
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["stream"] as? Bool, false)
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            XCTAssertEqual(input.compactMap { ($0["content"] as? [[String: String]])?.count }, [1, 3])
            let second = try XCTUnwrap(input.last?["content"] as? [[String: String]])
            XCTAssertEqual(second.last?["image_url"], "data:image/jpeg;base64," + jpeg(2).base64EncodedString())
            XCTAssertEqual(second.last?["detail"], "low")
        }
    }

    func testGeminiUsesInlineDataAndPreservesMixedIndexOrder() throws {
        let batch = [item("First", images: [jpeg(1), jpeg(2)]), item("Second"), item("Third", images: [jpeg(3)])]
        let data = try apiBody(.gemini, "gemini-3.1-flash-lite", batch)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(body["input"])
        XCTAssertNotNil(body["tools"])
        let config = try XCTUnwrap(body["generationConfig"] as? [String: Any])
        XCTAssertEqual(config["mediaResolution"] as? String, "MEDIA_RESOLUTION_LOW")
        let input = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(input.count, batch.count)
        for (index, message) in input.enumerated() {
            let parts = try XCTUnwrap(message["parts"] as? [[String: Any]])
            let text = try XCTUnwrap(parts.first?["text"] as? String)
            let evidence = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            XCTAssertEqual(evidence["index"] as? Int, index)
            let images = batch[index].imageJPEGs
            XCTAssertEqual(parts.count, images.count + 1)
            for (part, jpeg) in zip(parts.dropFirst(), images) {
                XCTAssertEqual(part["inlineData"] as? [String: String], ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()])
            }
        }
    }

    func testUnknownOrMismatchedModelsStayTextOnly() throws {
        let withImage = [item("First", images: [jpeg(1)])]
        let withoutImage = [item("First")]
        for (provider, model) in [(APIKeyProviderType.openAI, "gpt-5-text-only"), (.gemini, "gemini-3-text"), (.xAI, "gpt-6.1-sol")] {
            XCTAssertEqual(try apiBody(provider, model, withImage), try apiBody(provider, model, withoutImage))
        }
        let unknown = ChatGPTClassificationSettings(model: "unknown")
        XCTAssertEqual(try ChatGPTClassificationEngine.prepare(withImage, configuration: unknown).body,
                       try ChatGPTClassificationEngine.prepare(withoutImage, configuration: unknown).body)
    }

    func testCapabilityMatchesOnlyTheSelectedConnection() {
        var group = ClassifierTypeAsset(name: "Test", treeID: "t", treeRevision: 1, datasetID: "d", datasetRevision: 1,
                                        chatGPT: .init(model: "gpt-5.4-mini-2026-03-17"))
        XCTAssertTrue(ClassificationImageSupport.supports(group))
        group.classificationProvider = .apiKey
        group.apiKey = .init(profileID: "a", model: "gemini-3.1-flash-lite")
        XCTAssertFalse(ClassificationImageSupport.supports(group))
        XCTAssertFalse(ClassificationImageSupport.supports(group, providerProfiles: [.init(id: "b", type: .gemini), .init(id: "a", type: .openAI)]))
        XCTAssertTrue(ClassificationImageSupport.supports(group, providerProfiles: [.init(id: "a", type: .gemini)]))
        XCTAssertFalse(ClassificationImageSupport.supports(provider: .openAICompatible, model: "gpt-6.1-sol"))
    }

    func testImageOnlyCannotFallBackToSyntheticCaption() throws {
        let required = LLMClassificationRequest(staticPrefix: "Tags: Games", dynamicSuffix: "[Image-only post]",
            allowedTagNames: ["Games"], maximumTags: 2, imageJPEGs: [jpeg(1)], requiresImage: true)
        let invalid = LLMClassificationRequest(staticPrefix: "Tags: Games", dynamicSuffix: "[Image-only post]",
            allowedTagNames: ["Games"], maximumTags: 2, imageJPEGs: [Data()], requiresImage: true)
        XCTAssertThrowsError(try ChatGPTClassificationEngine.prepare([required], configuration: .init(model: "unknown"))) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertThrowsError(try apiBody(.openAI, "gpt-6.1-sol", [item("Mixed", images: [jpeg(1)]), invalid])) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertNoThrow(try ChatGPTClassificationEngine.prepare([required], configuration: configuration))
    }

    func testOnlyImagePlansDisableAPIRedirects() throws {
        for (type, model) in [(APIKeyProviderType.openAI, "gpt-6.1-sol"), (.gemini, "gemini-3.1-flash-lite"), (.xAI, "grok-4.7")] {
            let profile = APIKeyProviderProfile(id: "fixture", type: type)
            let settings = APIKeyClassificationSettings(profileID: profile.id, model: model)
            for images in [[], [jpeg(1)]] {
                let request = try APIKeyClassificationEngine.prepare([item("Caption", images: images)], configuration: settings, profile: profile)
                XCTAssertEqual(request.plan.rejectRedirects, !images.isEmpty)
            }
        }
    }

    func testRedirectDelegateRefusesToForwardAPIBody() throws {
        let delegate = URLSessionProviderHTTPClient.NoRedirects()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let source = try XCTUnwrap(URL(string: "https://source.invalid/request"))
        let redirect = try XCTUnwrap(URL(string: "https://redirect.invalid/request"))
        let task = session.dataTask(with: source) // Suspended, never sent.
        defer { task.cancel() }
        for status in [307, 308] {
            let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: status, httpVersion: nil,
                                                         headerFields: ["Location": redirect.absoluteString]))
            let rejected = expectation(description: "Redirect refused")
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: redirect)) {
                XCTAssertNil($0)
                rejected.fulfill()
            }
            wait(for: [rejected], timeout: 1)
        }
    }

    private final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var permits: Int
        init(_ count: Int) { permits = count }
        func check() throws {
            try lock.withLock {
                guard permits > 0 else { throw CancellationError() }
                permits -= 1
            }
        }
    }

    func testAPIKeyRevocationAfterFailureStopsRetryBeforeCountingOrSending() async throws {
        let profile = APIKeyProviderProfile(id: "fixture", type: .gemini, credential: "fixture-only",
            taggingRetryPolicy: .init(intervalSeconds: 1, maximumAttempts: 2))
        let http = URLSessionProviderHTTPClient { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        let client = APIKeyClassificationClient(profiles: { _ in profile }, http: http)
        let permit = Permit(1)
        do {
            _ = try await ClassificationDispatchGuard.$check.withValue({ try permit.check() }) {
                try await client.classify(profileID: profile.id,
                    configuration: .init(profileID: profile.id, model: "gemini-3.1-flash-lite"),
                    requests: [item("Preview", images: [jpeg(1)])])
            }
            XCTFail("Retry should have been cancelled")
        } catch is CancellationError {}
        let status = await client.status()
        XCTAssertEqual(status.requestsToday, 1)
        XCTAssertTrue(status.failedProfileIDs.isEmpty)
        await client.shutdown()
    }

    func testSubscriptionRevocationBeforeOrAfterReservationNeverSendsAndRestoresBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try VaultPrivateFile.createDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture: [String: Any] = ["schemaVersion": 1, "clientID": "oaiapp_test_fixture", "subject": "fixture",
            "accessToken": "fixture", "refreshToken": "fixture", "idToken": "fixture",
            "scopes": [ChatGPTPlanProtocol.requiredPlanScope], "expiresAt": Date().addingTimeInterval(3600).timeIntervalSinceReferenceDate]
        let account = root.appendingPathComponent("account.json")
        let data = try JSONSerialization.data(withJSONObject: fixture)
        #if os(Windows)
        try VaultPrivateFile.protectedData(data).write(to: account)
        #else
        try data.write(to: account)
        #endif
        try VaultPrivateFile.restrict(account)
        let http = ChatGPTHTTPClient { _, _ in XCTFail("Revoked request reached the sender") }
        let client = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 1, http: http)
        let status = await client.status()
        let settings = ChatGPTClassificationSettings(accountID: status.accountID, model: configuration.model)
        let engine = ChatGPTClassificationEngine(client: client, configuration: settings, modelVersion: "fixture")
        for allowedChecks in [0, 1] {
            let permit = Permit(allowedChecks)
            do {
                _ = try await ClassificationDispatchGuard.$check.withValue({ try permit.check() }) {
                    try await engine.classify(item("Preview", images: [jpeg(1)]))
                }
                XCTFail("Revoked request should not return a result")
            } catch let failure as ChatGPTClassificationFailure {
                XCTAssertTrue(failure.isCancellation)
                XCTAssertFalse(failure.dispatched)
            }
            let current = await client.status()
            XCTAssertEqual(current.requestsToday, 0)
            XCTAssertFalse(current.needsRetry)
        }
        await client.shutdown()
        let restarted = try ChatGPTAccountClient(directory: root, dailyRequestLimit: 1, http: http)
        let restored = await restarted.status()
        XCTAssertEqual(restored.requestsToday, 0)
        await restarted.shutdown()
    }
}
