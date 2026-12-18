import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VaultClassifierResearch

final class ChatGPTProviderFailureTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func response(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://fixture.test/v1/responses?prompt=private-prompt")!,
                        statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    private func body(code: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["error": ["code": code, "message": "private-message private-token"]])
    }

    func testKnownUsageCodesRemainDistinctFromGenericRateLimit() throws {
        for code in ["subscription_sharing_usage_limit_exceeded", "subscription_sharing_usage_unavailable", "insufficient_quota"] {
            let failure = ChatGPTProviderFailure.parse(response: response(429), body: try body(code: code))
            XCTAssertEqual(failure.kind, .usageLimit)
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.statusCode, 429)
        }
        let ordinary = ChatGPTProviderFailure.parse(response: response(429), body: try body(code: "rate_limit_exceeded"))
        XCTAssertEqual(ordinary.kind, .rateLimited)
        XCTAssertEqual(ordinary.code, "rate_limit_exceeded")
        XCTAssertEqual(ChatGPTProviderFailure(statusCode: 429).kind, .rateLimited)
    }

    func testStatusClassificationDoesNotTurnRequestFailuresIntoAccountFailures() {
        let cases: [(Int, ChatGPTProviderFailure.Kind)] = [
            (204, .requestRejected), (302, .requestRejected), (400, .requestRejected),
            (401, .signInRequired), (402, .accessDenied), (403, .accessDenied),
            (404, .requestRejected), (408, .serviceUnavailable), (422, .requestRejected),
            (429, .rateLimited), (500, .serviceUnavailable), (503, .serviceUnavailable), (599, .serviceUnavailable),
        ]
        for (status, kind) in cases {
            XCTAssertEqual(ChatGPTProviderFailure(statusCode: status).kind, kind, "HTTP \(status)")
        }
    }

    func testOAuthFailuresRequireSignInEvenWhenTokenEndpointUsesHTTP400() throws {
        for code in ["invalid_grant", "invalid_token", "invalid_client"] {
            let wire = try JSONSerialization.data(withJSONObject: ["error": code, "error_description": "private-token"])
            let failure = ChatGPTProviderFailure.parse(response: response(400), body: wire)
            XCTAssertEqual(failure.kind, .signInRequired)
            XCTAssertEqual(failure.statusCode, 400)
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(failure.localizedDescription.contains("private-token"))
        }
    }

    func testStructuredRateLimitCodesDoNotRequireAnHTTP429() {
        for code in ["rate_limit_exceeded", "rate_limit_error"] {
            let failure = ChatGPTProviderFailure(statusCode: 200, code: code)
            XCTAssertEqual(failure.kind, .rateLimited)
            XCTAssertEqual(failure.statusCode, 200)
            XCTAssertEqual(failure.code, code)
        }
    }

    func testRetainsOnlyStructuredDiagnosticsAndRedactsPrivateResponseData() throws {
        let failure = ChatGPTProviderFailure.parse(response: response(400, headers: [
            "x-request-id": "req_123-456.789", "Retry-After": "45", "Authorization": "Bearer private-token",
        ]), body: try body(code: "invalid_request_error"), now: now)
        XCTAssertEqual(failure.code, "invalid_request_error")
        XCTAssertEqual(failure.requestID, "req_123-456.789")
        XCTAssertEqual(failure.retryAfter, now.addingTimeInterval(45))
        for text in [failure.localizedDescription, String(describing: failure), String(reflecting: failure)] {
            XCTAssertTrue(text.contains("invalid_request_error"))
            XCTAssertTrue(text.contains("req_123-456.789"))
            for privateValue in ["private-message", "private-token", "private-prompt", "Authorization"] {
                XCTAssertFalse(text.contains(privateValue))
            }
        }
    }

    func testUnsafeOrOversizedIdentifiersAreDiscardedWithoutTruncation() throws {
        for identifier in ["", "message with private words", "Bearer secret", "user@example.test", "code\nsecret", "code\rsecret", "private/secret", "私密", String(repeating: "x", count: 129)] {
            let failure = ChatGPTProviderFailure.parse(response: response(429, headers: ["x-request-id": identifier]), body: try body(code: identifier))
            XCTAssertNil(failure.code)
            XCTAssertNil(failure.requestID)
            XCTAssertEqual(failure.kind, .rateLimited)
        }
        let boundary = String(repeating: "x", count: 128)
        let failure = ChatGPTProviderFailure(statusCode: 400, code: boundary, requestID: boundary)
        XCTAssertEqual(failure.code, boundary)
        XCTAssertEqual(failure.requestID, boundary)
    }

    func testTopLevelProviderAndOAuthCodesAreParsedWithoutTreatingMessagesAsCodes() {
        for wire in [#"{"code":"invalid_grant","message":"private-message"}"#, #"{"error":"invalid_grant","error_description":"private-message"}"#] {
            XCTAssertEqual(ChatGPTProviderFailure.parse(response: response(400), body: Data(wire.utf8)).code, "invalid_grant")
        }
        for wire in [#"{"error":{"message":"insufficient_quota"}}"#, #"{"message":"insufficient_quota"}"#,
                     #"{"error":{"code":42}}"#, #"{"error":{"code":null}}"#,
                     #"{"error":{"type":"insufficient_quota"}}"#] {
            XCTAssertNil(ChatGPTProviderFailure.parse(response: response(429), body: Data(wire.utf8)).code)
        }
    }

    func testRetryAfterAcceptsSecondsZeroAndHTTPDate() {
        for (header, expected) in [("0", now), ("120", now.addingTimeInterval(120)), (" 60 ", now.addingTimeInterval(60))] {
            XCTAssertEqual(ChatGPTProviderFailure.parse(response: response(429, headers: ["rEtRy-AfTeR": header]), body: Data(), now: now).retryAfter, expected)
        }
        let dated = ChatGPTProviderFailure.parse(response: response(503, headers: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"]), body: Data(), now: now)
        XCTAssertEqual(dated.retryAfter, Date(timeIntervalSince1970: 1_445_412_480))
    }

    func testRetryAfterRejectsMalformedUnboundedAndNonFiniteValues() {
        for header in ["", "-1", "+1", "1.5", "1e3", "nan", "inf", "120, 60", "120\nprivate-token",
                       "999999999999999999999999999999", String(repeating: "1", count: 129),
                       "Wed, 21 Oct 2015 07:28:00 GMT private-message", "Wed, 99 Oct 2015 07:28:00 GMT"] {
            XCTAssertNil(ChatGPTProviderFailure.parse(response: response(429, headers: ["Retry-After": header]), body: Data(), now: now).retryAfter)
        }
        XCTAssertNil(ChatGPTProviderFailure(statusCode: 429, retryAfter: Date(timeIntervalSince1970: .infinity)).retryAfter)
    }

    func testCaptureNeverStoresMoreThanSixteenKiBOrReadsCodeBeyondBound() throws {
        var capture = ChatGPTProviderFailureCapture(response: response(429, headers: ["x-request-id": "req_bounded", "Retry-After": "30"]), now: now)
        XCTAssertFalse(capture.append(Data(repeating: 32, count: 8_192)))
        XCTAssertTrue(capture.append(Data(repeating: 32, count: 32_768)))
        XCTAssertEqual(capture.bufferedByteCount, 16_384)
        XCTAssertTrue(capture.append(try body(code: "insufficient_quota")))
        XCTAssertEqual(capture.bufferedByteCount, 16_384)
        XCTAssertNil(capture.failure.code)
        XCTAssertEqual(capture.failure.kind, .rateLimited)
        XCTAssertEqual(capture.failure.requestID, "req_bounded")
        XCTAssertEqual(capture.failure.retryAfter, now.addingTimeInterval(30))
        let overlarge = Data(repeating: 32, count: 16_384) + (try body(code: "insufficient_quota"))
        XCTAssertNil(ChatGPTProviderFailure.parse(response: response(429), body: overlarge).code)
    }

    func testCompleteJSONAtCaptureBoundaryIsAcceptedButTruncatedJSONIsNot() throws {
        let json = try body(code: "insufficient_quota")
        var complete = ChatGPTProviderFailureCapture(response: response(429))
        XCTAssertTrue(complete.append(json + Data(repeating: 32, count: 16_384 - json.count)))
        XCTAssertEqual(complete.failure.code, "insufficient_quota")
        var truncated = ChatGPTProviderFailureCapture(response: response(429))
        truncated.append(Data(#"{"error":{"code":"insufficient_quota","message":""#.utf8))
        XCTAssertTrue(truncated.append(Data(repeating: 120, count: 32_768)))
        XCTAssertNil(truncated.failure.code)
        XCTAssertEqual(truncated.failure.kind, .rateLimited)
    }

    func testMalformedOrEmptyBodyStillPreservesHTTPHeaders() {
        for wire in ["", "<html>private-message</html>", #"{"error":{"code":"insufficient_"#, "[]", "null"] {
            let failure = ChatGPTProviderFailure.parse(response: response(503, headers: ["x-request-id": "req_partial"]), body: Data(wire.utf8))
            XCTAssertEqual(failure.kind, .serviceUnavailable)
            XCTAssertEqual(failure.requestID, "req_partial")
            XCTAssertNil(failure.code)
        }
    }

    func testOnlyPreStreamResponsesForbiddenIsAdmissionProof() async throws {
        for (method, path, status, expected) in [
            ("POST", "/responses", 403, true), ("GET", "/responses", 403, false),
            ("POST", "/other", 403, false), ("POST", "/responses", 402, false)
        ] {
            let url = URL(string: "https://fixture.test/\(UUID().uuidString)/responses")!
            ProviderFailureURLProtocol.install({ fixture in
                fixture.receive(status: status, headers: ["x-request-id": "req_permission"])
                let json = Data(#"{"error":{"code":"chatpass_v2_scope_not_authorized"}}"#.utf8)
                for byte in json { fixture.client?.urlProtocol(fixture, didLoad: Data([byte])) }
                fixture.client?.urlProtocolDidFinishLoading(fixture)
            }, for: url)
            defer { ProviderFailureURLProtocol.remove(for: url) }
            let client = ChatGPTHTTPClient { _, consume in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ProviderFailureURLProtocol.self]
                try await ChatGPTHTTP.send(URLRequest(url: url), configuration: configuration, consume: consume)
            }
            let plan = ChatGPTPlanProtocol.Request(url: URL(string: ChatGPTPlanProtocol.resource + path)!,
                method: method, contentType: nil, body: nil)
            do { _ = try await client.inference(plan, token: "fixture"); XCTFail("Expected rejection") }
            catch {
                let failure = try XCTUnwrap(error as? ChatGPTProviderFailure)
                XCTAssertEqual(failure.requestID, "req_permission")
                XCTAssertEqual(failure.code, "chatpass_v2_scope_not_authorized")
                XCTAssertEqual(failure.deniedBeforeInference, expected)
            }
        }
    }

    func testSinkCapturesChunkedErrorAndDoesNotPassItToSuccessfulConsumer() async throws {
        let capture = ProviderFailureChunkCapture()
        let json = try body(code: "subscription_sharing_usage_limit_exceeded")
        do {
            try await sendFixture { fixture in
                fixture.receive(status: 429, headers: ["Content-Type": "application/json", "x-request-id": "req_chunked", "Retry-After": "10"])
                for byte in json { fixture.client?.urlProtocol(fixture, didLoad: Data([byte])) }
                fixture.client?.urlProtocolDidFinishLoading(fixture)
            } consume: { capture.append($0) }
            XCTFail("Rejected HTTP response must throw")
        } catch {
            let failure = try XCTUnwrap(error as? ChatGPTProviderFailure)
            XCTAssertEqual(failure.kind, .usageLimit)
            XCTAssertEqual(failure.code, "subscription_sharing_usage_limit_exceeded")
            XCTAssertEqual(failure.requestID, "req_chunked")
            XCTAssertNotNil(failure.retryAfter)
        }
        XCTAssertEqual(capture.data, Data())
    }

    func testSinkPreservesProviderFailureWhenErrorBodyTransportBreaks() async throws {
        for completeBody in [false, true] {
            let payload: Data
            if completeBody { payload = try body(code: "insufficient_quota") }
            else { payload = Data(#"{"error":{"code":"insufficient_"#.utf8) }
            do {
                try await sendFixture { fixture in
                    // A declared media type avoids Foundation withholding the
                    // headers while sniffing this short, unfinished body.
                    fixture.receive(status: 429, headers: ["Content-Type": "application/json", "x-request-id": "req_interrupted"])
                    fixture.client?.urlProtocol(fixture, didLoad: payload)
                    // Give queued data delivery a turn before failing the
                    // synthetic transport; an immediate failure can discard it.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                        fixture.client?.urlProtocol(fixture, didFailWithError: URLError(.networkConnectionLost))
                    }
                } consume: { _ in XCTFail("Error body entered the successful consumer") }
                XCTFail("Interrupted rejected response must throw")
            } catch {
                let failure = try XCTUnwrap(error as? ChatGPTProviderFailure, "Actual error type \(type(of: error)); domain \((error as NSError).domain); code \((error as NSError).code)")
                XCTAssertEqual(failure.statusCode, 429)
                XCTAssertEqual(failure.requestID, "req_interrupted")
                XCTAssertEqual(failure.code, completeBody ? "insufficient_quota" : nil)
                XCTAssertEqual(failure.kind, completeBody ? .usageLimit : .rateLimited)
            }
        }
    }

    func testSinkDoesNotInventProviderDetailsWhenTransportFailsBeforeHeaders() async throws {
        do {
            try await sendFixture { fixture in
                fixture.client?.urlProtocol(fixture, didFailWithError: URLError(.networkConnectionLost))
            } consume: { _ in XCTFail("A failed transport cannot deliver response bytes") }
            XCTFail("Transport failure must throw")
        } catch {
            XCTAssertNil(error as? ChatGPTProviderFailure)
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
    }

    func testSinkEndsOversizedErrorBodyWithTypedFailure() async throws {
        do {
            try await sendFixture { fixture in
                fixture.receive(status: 503, headers: ["x-request-id": "req_large"])
                fixture.client?.urlProtocol(fixture, didLoad: Data(repeating: 120, count: 65_536))
                fixture.client?.urlProtocolDidFinishLoading(fixture)
            } consume: { _ in XCTFail("Error body entered the successful consumer") }
            XCTFail("Oversized rejected response must throw")
        } catch {
            let failure = try XCTUnwrap(error as? ChatGPTProviderFailure)
            XCTAssertEqual(failure.kind, .serviceUnavailable)
            XCTAssertEqual(failure.requestID, "req_large")
            XCTAssertNil(failure.code)
        }
    }

    func testSinkCancellationDuringErrorBodyRemainsCancellation() async throws {
        let started = expectation(description: "Rejected response began")
        let task = Task {
            try await sendFixture { fixture in
                fixture.receive(status: 429)
                fixture.client?.urlProtocol(fixture, didLoad: Data(#"{"error":{"code":"unfinished"#.utf8))
                started.fulfill()
                // Keep the synthetic response open until the caller cancels.
            } consume: { _ in XCTFail("Error body entered the successful consumer") }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testSinkDeadlineBoundsStalledRejectedBodiesWithInfiniteRequestTimeout() async throws {
        for status in [429, 503] {
            for completeBody in [false, true] {
                let code = status == 429 ? "insufficient_quota" : "upstream_unavailable"
                let payload: Data
                if completeBody { payload = try body(code: code) }
                else { payload = Data(#"{"error":{"code":"unfinished"#.utf8) }
                let completed = expectation(description: "Stalled HTTP \(status) completed")
                let stopped = expectation(description: "Stalled HTTP \(status) transport stopped")
                let task = Task { () -> ChatGPTProviderFailure? in
                    defer { completed.fulfill() }
                    do {
                        try await sendFixture(errorBodyCaptureTimeout: 0.1, withoutDeadline: true) { fixture in
                            fixture.setStopHandler { stopped.fulfill() }
                            fixture.receive(status: status, headers: ["Content-Type": "application/json", "x-request-id": "req_stalled", "Retry-After": "30"])
                            fixture.client?.urlProtocol(fixture, didLoad: payload)
                            // Never finish the body: only the capture deadline
                            // can release this otherwise unbounded request.
                        } consume: { _ in XCTFail("Rejected response bytes reached the successful consumer") }
                        XCTFail("A stalled rejected response must fail")
                    } catch let failure as ChatGPTProviderFailure {
                        return failure
                    } catch {
                        XCTFail("Expected captured provider failure, received \(type(of: error))")
                    }
                    return nil
                }
                await fulfillment(of: [completed, stopped], timeout: 2)
                // If the deadline regresses, cancel the fixture after the test
                // reports its timeout instead of leaving the test run hung.
                task.cancel()
                let outcome = await task.value
                let failure = try XCTUnwrap(outcome)
                XCTAssertEqual(failure.statusCode, status)
                XCTAssertEqual(failure.code, completeBody ? code : nil)
                XCTAssertEqual(failure.kind, status == 503 ? .serviceUnavailable : (completeBody ? .usageLimit : .rateLimited))
                XCTAssertEqual(failure.requestID, "req_stalled")
                XCTAssertNotNil(failure.retryAfter)
            }
        }
    }

    func testSinkCancellationStopsRejectedTransportBeforeItsCaptureDeadline() async throws {
        let started = expectation(description: "Rejected response began")
        let stopped = expectation(description: "Cancelled transport stopped")
        let task = Task {
            try await sendFixture(errorBodyCaptureTimeout: 0.2, withoutDeadline: true) { fixture in
                fixture.setStopHandler { stopped.fulfill() }
                fixture.receive(status: 429, headers: ["Content-Type": "application/json"])
                fixture.client?.urlProtocol(fixture, didLoad: Data(#"{"error":{"code":"unfinished"#.utf8))
                started.fulfill()
            } consume: { _ in XCTFail("Rejected response bytes reached the successful consumer") }
        }
        await fulfillment(of: [started], timeout: 2)
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [stopped], timeout: 2)
        // Exercise the cancelled timer's former deadline. A queued timer event
        // must not resume again, restart transport or feed the response parser.
        try await Task.sleep(nanoseconds: 250_000_000)
    }

    func testSuccessfulStreamCanOutlastErrorBodyCaptureDeadline() async throws {
        let capture = ProviderFailureChunkCapture()
        let bytes = Data("data: synthetic-success\n\n".utf8)
        try await sendFixture(errorBodyCaptureTimeout: 0.025, withoutDeadline: true) { fixture in
            fixture.receive(status: 200, headers: ["Content-Type": "text/event-stream"])
            fixture.client?.urlProtocol(fixture, didLoad: bytes)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                fixture.client?.urlProtocolDidFinishLoading(fixture)
            }
        } consume: { capture.append($0) }
        XCTAssertEqual(capture.data, bytes)
    }

    func testSinkSuccessfulStreamingStillDeliversBytesAndTransportErrors() async throws {
        let capture = ProviderFailureChunkCapture()
        let bytes = Data("data: synthetic-success\n\n".utf8)
        try await sendFixture { fixture in
            fixture.receive(status: 200, headers: ["Content-Type": "text/event-stream"])
            fixture.client?.urlProtocol(fixture, didLoad: bytes)
            fixture.client?.urlProtocolDidFinishLoading(fixture)
        } consume: { capture.append($0) }
        XCTAssertEqual(capture.data, bytes)
        do {
            try await sendFixture { fixture in
                fixture.receive(status: 200, headers: ["Content-Type": "text/event-stream"])
                fixture.client?.urlProtocol(fixture, didFailWithError: URLError(.networkConnectionLost))
            } consume: { _ in }
            XCTFail("Successful headers cannot erase a transport failure")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
    }

    private func sendFixture(
        errorBodyCaptureTimeout: TimeInterval = 5,
        withoutDeadline: Bool = false,
        _ handler: @escaping @Sendable (ProviderFailureURLProtocol) -> Void,
        consume: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let url = URL(string: "https://fixture.test/\(UUID().uuidString)/responses")!
        ProviderFailureURLProtocol.install(handler, for: url)
        defer { ProviderFailureURLProtocol.remove(for: url) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderFailureURLProtocol.self]
        var request = URLRequest(url: url)
        if withoutDeadline { request.timeoutInterval = .infinity }
        try await ChatGPTHTTP.send(request, configuration: configuration, errorBodyCaptureTimeout: errorBodyCaptureTimeout, consume: consume)
    }
}

private final class ProviderFailureChunkCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    var data: Data { lock.withLock { bytes } }
    func append(_ data: Data) { lock.withLock { bytes.append(data) } }
}

private final class ProviderFailureURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handlers: [URL: @Sendable (ProviderFailureURLProtocol) -> Void] = [:]
    private let lifecycleLock = NSLock()
    private var stopHandler: (@Sendable () -> Void)?

    static func install(_ handler: @escaping @Sendable (ProviderFailureURLProtocol) -> Void, for url: URL) {
        lock.withLock { handlers[url] = handler }
    }
    static func remove(for url: URL) { _ = lock.withLock { handlers.removeValue(forKey: url) } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let handler = Self.lock.withLock({ Self.handlers[url] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        handler(self)
    }
    func setStopHandler(_ handler: @escaping @Sendable () -> Void) {
        lifecycleLock.withLock { stopHandler = handler }
    }
    override func stopLoading() {
        let handler = lifecycleLock.withLock { stopHandler }
        handler?()
    }
    func receive(status: Int, headers: [String: String] = [:]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                                                           httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
    }
}
